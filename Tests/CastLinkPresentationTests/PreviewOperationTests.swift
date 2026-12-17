import CastLinkAppCore
import CastLinkAppDemo
import CastLinkCore
import CastLinkPresentation
import Simulation
import XCTest

/// 在手机的预览上操作车载界面的那一页：几时开、几时收、几时替用户放开手指，
/// 屏上写哪几个字。
final class PreviewOperationTests: XCTestCase {
    private let chinese = CastPresentation(copy: .chineseSimplified)
    private let english = CastPresentation(copy: .english)
    private static let easyConn = SinkID("easyconn.reverse")
    private let preview = CastPreview(rowID: "car", width: 1904, height: 672)

    func testGestureOwnershipChangesEvenWhenTurningTwiceReturnsToTheOriginalOrientation() {
        var operation = PreviewOperation()
        operation.open()
        let original = operation.gestureGeneration
        XCTAssertFalse(operation.select(.operating))
        XCTAssertEqual(operation.gestureGeneration, original)
        XCTAssertTrue(operation.toggleOrientation())
        XCTAssertTrue(operation.toggleOrientation())
        XCTAssertEqual(operation.orientation, .landscape)
        XCTAssertNotEqual(operation.gestureGeneration, original)
        let rotated = operation.gestureGeneration
        operation.pressRefused()
        XCTAssertNotEqual(operation.gestureGeneration, rotated)
        let blocked = operation.gestureGeneration
        operation.blockedNoticeExpired()
        XCTAssertEqual(operation.gestureGeneration, blocked)
        operation.select(.operating)
        let active = operation.gestureGeneration
        operation.close()
        operation.open()
        XCTAssertNotEqual(operation.gestureGeneration, active)
    }

    func testARecoveredFrameSaysItIsOnlyWatchingUntilTheUserOptsIn() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        for ui in [chinese, english] {
            var operation = PreviewOperation()
            operation.open()
            XCTAssertTrue(operation.pictureInterrupted())
            XCTAssertFalse(operation.pictureInterrupted())
            let recovered = try XCTUnwrap(
                ui.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
            XCTAssertEqual(recovered.notice, ui.copy.previewUpdated)
            XCTAssertEqual(recovered.guidance, ui.copy.previewUpdated)
            XCTAssertFalse(recovered.acceptsTouches)
            XCTAssertTrue(recovered.canSelectOperation)
            operation.select(.operating)
            let live = try XCTUnwrap(
                ui.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
            XCTAssertTrue(live.acceptsTouches)
            XCTAssertNil(live.notice)
        }
        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }

    func testChoosingWatchAfterRecoveryClearsTheNoticeButNeverGrantsControl() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        for ui in [chinese, english] {
            var operation = PreviewOperation()
            operation.open()
            func screen() throws -> PreviewOperationScreen {
                try XCTUnwrap(
                    ui.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
            }
            for _ in 0..<2 {
                XCTAssertTrue(operation.pictureInterrupted())
                XCTAssertEqual(try screen().notice, ui.copy.previewUpdated)
                let generation = operation.gestureGeneration
                XCTAssertFalse(operation.select(.watching), "已在观看，不应再取消一次触控")
                let watching = try screen()
                XCTAssertNil(watching.notice, "主动选择继续观看后不能一直挡住实时画面")
                XCTAssertEqual(watching.guidance, ui.copy.previewWatchHint)
                XCTAssertTrue(operation.needsConfirmation)
                XCTAssertEqual(operation.gestureGeneration, generation)
                XCTAssertEqual(watching.mode, .watching)
                XCTAssertFalse(watching.acceptsTouches)
                operation.select(.operating)
                XCTAssertTrue(try screen().acceptsTouches)
            }
        }
        await world.controller.stopCasting()
        await world.controller.stopDiscovery()
    }

    /// 点开就是「操作」、横屏：入口写的就是「操作」，车载界面是宽的。
    func testOpeningGoesStraightToOperatingInLandscape() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.isOpen)
        operation.open()
        XCTAssertTrue(operation.isOpen)
        XCTAssertEqual(operation.mode, .operating)
        XCTAssertEqual(operation.orientation, .landscape)
        XCTAssertFalse(operation.isBlockedByCar)
    }

    /// 上一次切到「观看」再点「完成」：下一次点开还是「操作」（入口写的是「操作」）。方向留着上一次选的。
    func testReopeningOperatesAgainAndKeepsTheOrientationChosen() {
        var operation = PreviewOperation()
        operation.open()
        operation.select(.watching)
        operation.toggleOrientation()
        XCTAssertEqual(operation.orientation, .portrait)
        operation.close()
        XCTAssertFalse(operation.isOpen)

        operation.open()
        XCTAssertEqual(operation.mode, .operating)
        XCTAssertEqual(operation.orientation, .portrait, "方向不靠转手机，选过的留着")
    }

    /// 从「操作」切走、切横竖、收起的那一下，手指可能还按着：要替用户放开（不放的话车载界面那头这根手指一直按着）。
    /// 本来就没在操作的不用。
    func testLeavingOperationReleasesFingersStillDown() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.close(), "没开着：什么都不做")
        XCTAssertFalse(operation.select(.watching), "没开着：不理")
        XCTAssertFalse(operation.toggleOrientation(), "没开着：不理")
        XCTAssertEqual(operation.orientation, .landscape)

        operation.open()
        XCTAssertFalse(operation.select(.operating), "本来就是「操作」")
        XCTAssertTrue(operation.toggleOrientation(), "正在操作时切横竖：放开")
        XCTAssertTrue(operation.select(.watching), "从「操作」切走：放开")
        XCTAssertFalse(operation.select(.watching))
        XCTAssertFalse(operation.toggleOrientation(), "观看时切横竖：没有手指要放")
        XCTAssertFalse(operation.select(.operating), "切回「操作」：没有手指要放")
        XCTAssertTrue(operation.close(), "正在操作时收起：放开")

        operation.open()
        operation.select(.watching)
        XCTAssertFalse(operation.close(), "观看时收起：没有手指要放")
    }

    func testInterruptingControlReturnsToWatchingUntilTheUserChoosesControl() {
        var operation = PreviewOperation()
        operation.open()
        XCTAssertTrue(operation.pictureInterrupted(), "第一次中断要撤销手势")
        XCTAssertFalse(operation.pictureInterrupted(), "重复报中断不用再发一次取消")
        XCTAssertEqual(operation.mode, .watching)
        XCTAssertTrue(operation.needsConfirmation)
        XCTAssertFalse(operation.isBlockedByCar)
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true))
        operation.select(.operating)
        XCTAssertFalse(operation.needsConfirmation)
        XCTAssertTrue(operation.acceptsTouches(hasPicture: true))
        operation.pictureInterrupted()
        operation.close()
        operation.open()
        XCTAssertFalse(operation.needsConfirmation, "重新从首页主动打开时不沿用中断状态")
    }

    /// 触摸只在「开着 + 操作 + 画面正显示着」时送进车载界面：人看不到当前的画面就不让他点。
    func testTouchesAreAcceptedOnlyWhileOperatingWithThePictureShowing() {
        var operation = PreviewOperation()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "没开着")
        operation.open()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: false), "还没出画")
        XCTAssertTrue(operation.acceptsTouches(hasPicture: true))
        operation.select(.watching)
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "观看：不送")
        operation.select(.operating)
        operation.close()
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true), "收起了")
    }

    /// 车机优先：提示退场并不自动恢复手机触控。
    func testARefusedPressIsSaidUntilItNoLongerHolds() {
        var operation = PreviewOperation()
        operation.pressRefused()
        XCTAssertFalse(operation.isBlockedByCar, "没开着：不记")

        operation.open()
        operation.pressRefused()
        XCTAssertTrue(operation.isBlockedByCar)
        XCTAssertEqual(operation.mode, .watching)
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true))
        operation.blockedNoticeExpired()
        XCTAssertFalse(operation.isBlockedByCar, "到点了")
        XCTAssertFalse(operation.acceptsTouches(hasPicture: true))
        operation.pressRefused()
        XCTAssertFalse(operation.isBlockedByCar, "观看时晚到的一句不记")

        operation.select(.operating)
        XCTAssertTrue(operation.acceptsTouches(hasPicture: true))
        operation.pressRefused()
        XCTAssertTrue(operation.isBlockedByCar)
        operation.select(.operating)
        XCTAssertFalse(operation.isBlockedByCar, "主动选择操作时撤下旧提示")

        operation.pressRefused()
        operation.close()
        XCTAssertFalse(operation.isBlockedByCar, "收起了")
        operation.open()
        XCTAssertFalse(operation.isBlockedByCar, "再点开是干净的")
    }

    /// 车机名和状态分开，画面下方说清触控范围。没有「停止投屏」，没有分辨率。
    func testTheScreenDescribesTheCurrentModeAndTheDestinationOrientation() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        let name = chinese.displayName(of: try XCTUnwrap(snapshot.session).peer)
        var operation = PreviewOperation()
        operation.open()

        let landscape = try XCTUnwrap(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(landscape.title, name)
        XCTAssertEqual(landscape.status, chinese.copy.statusCasting)
        XCTAssertEqual(landscape.guidance, chinese.copy.previewControlHint)
        XCTAssertEqual(landscape.watchTitle, "观看")
        XCTAssertEqual(landscape.operateTitle, "操作")
        XCTAssertEqual(landscape.mode, .operating)
        XCTAssertEqual(landscape.orientation, .landscape)
        XCTAssertEqual(landscape.orientationTitle, "竖屏", "横放时写的是点了之后变成什么")
        XCTAssertEqual(landscape.doneTitle, "完成")
        XCTAssertNil(landscape.notice)
        XCTAssertTrue(landscape.isLive)
        XCTAssertTrue(landscape.acceptsTouches)
        XCTAssertEqual(landscape.width, 1904)
        XCTAssertEqual(landscape.height, 672)
        XCTAssertEqual(landscape.pictureLabel, "车载界面，操作中")

        operation.toggleOrientation()
        operation.select(.watching)
        let portrait = try XCTUnwrap(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(portrait.orientationTitle, "横屏")
        XCTAssertEqual(portrait.mode, .watching)
        XCTAssertEqual(portrait.guidance, chinese.copy.previewWatchHint)
        XCTAssertFalse(portrait.acceptsTouches)
        XCTAssertEqual(portrait.pictureLabel, "投屏画面", "观看时旁白不说「操作中」")

        let words = [
            landscape.title, landscape.watchTitle, landscape.operateTitle, landscape.orientationTitle,
            landscape.doneTitle, portrait.orientationTitle, landscape.guidance, portrait.guidance,
        ]
        for word in words {
            XCTAssertFalse(word.contains("停止"), word)
            XCTAssertFalse(word.contains("×"), word)
        }

        let inEnglish = try XCTUnwrap(
            english.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(inEnglish.watchTitle, "View")
        XCTAssertEqual(inEnglish.operateTitle, "Control")
        XCTAssertEqual(inEnglish.orientationTitle, "Landscape")
        XCTAssertEqual(inEnglish.doneTitle, "Done")
    }

    /// 画面那一块上的一句：还没出画先说「正在接收画面」（这时被挡不被挡都不说）；出了画、按下被车机挡掉才说
    /// 「车机屏幕正在操作」；切到「观看」就不说。
    func testTheNoticeOverThePicture() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let snapshot = await world.controller.snapshot
        var operation = PreviewOperation()
        operation.open()
        func notice(hasPicture: Bool) -> String? {
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: hasPicture)?
                .notice
        }
        XCTAssertEqual(notice(hasPicture: false), "正在接收画面")
        XCTAssertNil(notice(hasPicture: true))
        XCTAssertEqual(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: false)?
                .guidance, chinese.copy.previewExitHint)

        operation.pressRefused()
        XCTAssertEqual(notice(hasPicture: true), "车机屏幕正在操作")
        let blocked = try XCTUnwrap(
            chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        XCTAssertEqual(blocked.status, chinese.copy.previewCarPriority)
        XCTAssertEqual(blocked.guidance, chinese.copy.previewCarHasControl)
        XCTAssertEqual(notice(hasPicture: false), "正在接收画面", "没有画面时先说这一句")
        XCTAssertEqual(
            english.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true)?
                .notice,
            "The car’s screen is in use")

        operation.blockedNoticeExpired()
        XCTAssertNil(notice(hasPicture: true))
    }

    /// 断了在重连、等网络：这一页留着，说明状态。上一刻的画面还在，也不保留蓝框或接收触摸。
    func testWhileTheCarReconnectsTheScreenStaysAndSaysSo() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var operation = PreviewOperation()
        operation.open()
        func screen() throws -> PreviewOperationScreen {
            try XCTUnwrap(
                chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: true))
        }
        XCTAssertTrue(try screen().isLive)
        XCTAssertNil(try screen().notice)

        var session = try XCTUnwrap(snapshot.session)
        session.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        snapshot.session = session
        XCTAssertFalse(try screen().isLive)
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title)
        XCTAssertTrue(try screen().notice?.hasPrefix("连接中断，正在重新连接") ?? false)
        XCTAssertFalse(try screen().acceptsTouches)
        XCTAssertFalse(try screen().canSelectOperation)
        XCTAssertEqual(try screen().mode, .watching)

        operation.pressRefused()
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title, "先说断了")

        session.phase = .waitingForLink
        snapshot.session = session
        XCTAssertFalse(try screen().isLive)
        XCTAssertEqual(try screen().notice, chinese.status(of: session).title)
        XCTAssertFalse(try screen().acceptsTouches)
        XCTAssertEqual(try screen().pictureLabel, chinese.copy.previewLabel)

        session.phase = .streaming(.hd1080p30)
        snapshot.session = session
        operation.blockedNoticeExpired()
        XCTAssertTrue(try screen().isLive)
        XCTAssertNil(try screen().notice, "连回来就撤")
    }

    func testWhileTheCarIsAwayOrThePreviewLacksAFreshPictureControlIsUnavailable() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        var snapshot = await world.controller.snapshot
        var operation = PreviewOperation()
        operation.open()
        func screen(_ picture: Bool) throws -> PreviewOperationScreen {
            try XCTUnwrap(
                chinese.previewOperation(operation, preview: preview, snapshot: snapshot, hasPicture: picture)
            )
        }
        XCTAssertTrue(try screen(true).canSelectOperation)
        XCTAssertFalse(try screen(false).canSelectOperation)
        XCTAssertFalse(try screen(false).acceptsTouches)
        snapshot.session?.presence = .away
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot))
        XCTAssertFalse(try screen(true).canSelectOperation)
        XCTAssertFalse(try screen(true).acceptsTouches)
        XCTAssertNotNil(try screen(true).notice)
        snapshot.session?.presence = .recovering
        XCTAssertFalse(try screen(true).canSelectOperation)
        XCTAssertEqual(try screen(true).notice, chinese.copy.previewRestoring)
        snapshot.session?.presence = .presenting
        for activity in [
            SourceActivity(isRecallingPhone: true),
            SourceActivity(isSwitchingWiFi: true),
            SourceActivity(isReconnectingWiFi: true),
        ] {
            snapshot.session?.sourceActivity = activity
            XCTAssertFalse(try screen(true).acceptsTouches)
            XCTAssertFalse(try screen(true).canSelectOperation)
            XCTAssertEqual(try screen(true).mode, .watching)
        }
    }

    /// 没开着、没有预览那一块（设置里关了、这一次投屏收场了）：没有这一页——开着的由视图模型收起。
    func testThereIsNoScreenWithoutAnOpenOperationAPreviewAndACast() async throws {
        let world = try await DemoWorld.freeze(at: .casting)
        let casting = await world.controller.snapshot
        var operation = PreviewOperation()
        XCTAssertNil(
            chinese.previewOperation(operation, preview: preview, snapshot: casting, hasPicture: true))

        operation.open()
        XCTAssertNotNil(
            chinese.previewOperation(operation, preview: preview, snapshot: casting, hasPicture: true))
        XCTAssertNil(chinese.previewOperation(operation, preview: nil, snapshot: casting, hasPicture: true))

        let idle = try await DemoWorld.freeze(at: .carNearby)
        let notCasting = await idle.controller.snapshot
        XCTAssertNil(
            chinese.previewOperation(operation, preview: preview, snapshot: notCasting, hasPicture: true))
    }

    /// 「全屏操作」只在传输中可用。
    func testTheEntryOnTheCardWorksOnlyWhileThePictureIsOut() async throws {
        let casting = try await DemoWorld.freeze(at: .casting)
        var snapshot = await casting.controller.snapshot
        XCTAssertTrue(CastPresentation.canOperatePreview(snapshot))

        var session = try XCTUnwrap(snapshot.session)
        session.phase = .starting(.hd1080p30)
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "还在等画面")
        session.phase = .reconnecting(
            attempt: 1, cause: CastFailure(stage: .media, reason: .connectionLost, detail: ""))
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "断了在重连")
        session.phase = .waitingForLink
        snapshot.session = session
        XCTAssertFalse(CastPresentation.canOperatePreview(snapshot), "在等网络")

        let connecting = try await DemoWorld.freeze(at: .connecting)
        let stillConnecting = await connecting.controller.snapshot
        XCTAssertFalse(CastPresentation.canOperatePreview(stillConnecting))
        let idle = try await DemoWorld.freeze(at: .carNearby)
        let notCasting = await idle.controller.snapshot
        XCTAssertFalse(CastPresentation.canOperatePreview(notCasting))
    }

    // MARK: 这一页怎么摆在屏上

    /// 屏上的一块（界面坐标，原点在屏的左上角）。
    private struct Placed: Equatable {
        let left: Double
        let top: Double
        let right: Double
        let bottom: Double
    }

    /// 一部手机此刻的屏：整个屏的宽高，安全区外面四边系统各占多少（界面坐标）。
    private struct Screen {
        let width: Double
        let height: Double
        let outside: PreviewStageLayout.Insets

        /// 带刘海的手机竖着拿：上面摄像头和状态栏那一条 47 点，底下横条 34 点。
        static let iPhone14Upright = Screen(
            width: 390, height: 844, outside: PreviewStageLayout.Insets(top: 47, bottom: 34))
        /// 同一台手机横着拿、界面跟着转了：两边各 47 点，底下横条 21 点。
        static let iPhone14OnItsSide = Screen(
            width: 844, height: 390, outside: PreviewStageLayout.Insets(leading: 47, bottom: 21, trailing: 47)
        )

        var safeWidth: Double { width - outside.leading - outside.trailing }
        var safeHeight: Double { height - outside.top - outside.bottom }
        /// 安全区那一块。
        var safe: Placed {
            Placed(
                left: outside.leading, top: outside.top, right: width - outside.trailing,
                bottom: height - outside.bottom)
        }

        /// 照界面那一头的做法摆（`PreviewOperationView`）：给安全区里的宽高和界面读到的四边。
        /// - Parameter reported: 界面读到的四边；不给就是真的那四个数。
        func layout(
            _ orientation: PreviewOperation.Orientation, reported: PreviewStageLayout.Insets? = nil
        ) -> PreviewStageLayout {
            PreviewStageLayout(
                safeWidth: safeWidth, safeHeight: safeHeight, safeArea: reported ?? outside,
                orientation: orientation)
        }

        /// 这一页自己坐标系里的一块落在屏上的哪里。和界面那一头一样：这一页的中心摆在安全区的中心，再绕中心顺时针
        /// 转 `rotationDegrees`（SwiftUI 的 `rotationEffect`，正的是顺时针）。
        func place(_ layout: PreviewStageLayout, x: ClosedRange<Double>, y: ClosedRange<Double>) -> Placed {
            let centerX = outside.leading + safeWidth / 2
            let centerY = outside.top + safeHeight / 2
            let corners = [(x.lowerBound, y.lowerBound), (x.upperBound, y.upperBound)].map {
                corner -> (x: Double, y: Double) in
                let dx = corner.0 - layout.width / 2
                let dy = corner.1 - layout.height / 2
                switch layout.rotationDegrees {
                case 90: return (centerX - dy, centerY + dx)
                case -90: return (centerX + dy, centerY - dx)
                default: return (centerX + dx, centerY + dy)
                }
            }
            return Placed(
                left: min(corners[0].x, corners[1].x), top: min(corners[0].y, corners[1].y),
                right: max(corners[0].x, corners[1].x), bottom: max(corners[0].y, corners[1].y))
        }

        /// 整个这一页落在屏上的哪里。
        func page(_ layout: PreviewStageLayout) -> Placed {
            place(layout, x: 0...layout.width, y: 0...layout.height)
        }

        func place(_ layout: PreviewStageLayout, _ rect: PreviewRect) -> Placed {
            place(
                layout, x: rect.x...(rect.x + rect.width),
                y: rect.y...(rect.y + rect.height))
        }
    }

    /// 844 × 390，两边各 59，底边 21。胶囊浮在上面，不再扣掉顶栏、提示和外描边。
    func testSixteenByNineFillsTheSafeHeightAndLeavesOneUsableSideGutter() throws {
        let landscape = PreviewStageLayout(safeWidth: 726, safeHeight: 369, orientation: .landscape)
        let picture = try XCTUnwrap(landscape.pictureRect(videoWidth: 1920, videoHeight: 1080))
        XCTAssertEqual(picture, PreviewRect(x: 0, y: 0, width: 656, height: 369))
    }

    func testWideAndNearlyFullPicturesUseEverySafeColumnWithoutCropping() throws {
        let landscape = PreviewStageLayout(safeWidth: 726, safeHeight: 369, orientation: .landscape)
        let wide = try XCTUnwrap(landscape.pictureRect(videoWidth: 1904, videoHeight: 672))
        XCTAssertEqual(wide.x, 0, accuracy: 0.001)
        XCTAssertEqual(wide.width, 726, accuracy: 0.001)
        XCTAssertEqual(wide.height, 256.2353, accuracy: 0.001)
        XCTAssertEqual(wide.y + wide.height / 2, 184.5, accuracy: 0.001)
        let almost = try XCTUnwrap(landscape.pictureRect(videoWidth: 1920, videoHeight: 960))
        XCTAssertEqual(almost, PreviewRect(x: 0, y: 3, width: 726, height: 363))
    }

    func testUprightPhoneUsesTheWholeWidthBetweenTheStatusBarAndHomeIndicator() throws {
        let screen = Screen.iPhone14Upright
        let layout = screen.layout(.portrait)
        XCTAssertEqual(layout.rotationDegrees, 0)
        XCTAssertEqual(layout.width, 390)
        XCTAssertEqual(layout.height, 763, "整个屏 844 点，去掉顶上 47、底下 34")
        XCTAssertEqual(screen.page(layout), screen.safe, "这一页不出安全区")
        let rect = try XCTUnwrap(layout.pictureRect(videoWidth: 1904, videoHeight: 672))
        XCTAssertEqual(rect.width, 390, accuracy: 0.001)
        XCTAssertEqual(rect.height, 137.647, accuracy: 0.001)
        XCTAssertEqual(rect.y + rect.height / 2, 381.5, accuracy: 0.001)
    }

    /// 开方向锁时，原安全区上端是摄像头，下端是横条，两头不必人为补成一样宽。
    func testLockedOrientationSpendsTheEntireAsymmetricSafeLength() throws {
        let screen = Screen.iPhone14Upright
        let layout = screen.layout(.landscape)
        XCTAssertEqual(layout.rotationDegrees, 90)
        XCTAssertEqual(layout.width, 763)
        XCTAssertEqual(layout.height, 390)
        let wide = try XCTUnwrap(layout.pictureRect(videoWidth: 1904, videoHeight: 672))
        let placed = screen.place(layout, wide)
        XCTAssertEqual(placed.top, 47, accuracy: 0.001)
        XCTAssertEqual(placed.bottom, 810, accuracy: 0.001)
    }

    /// 系统有时四个 inset 读到的全是零；GeometryReader 给出的安全尺寸仍是边界。
    func testEveryRotationFillsOneAxisAndRespectsTheRealSafeAreaEvenWhenInsetsReadZero() throws {
        for screen in [Screen.iPhone14Upright, .iPhone14OnItsSide] {
            for reported in [screen.outside, .init()] {
                for orientation in [PreviewOperation.Orientation.landscape, .portrait] {
                    let layout = screen.layout(orientation, reported: reported)
                    let turned = (orientation == .portrait) != (screen.height > screen.width)
                    XCTAssertEqual(layout.rotationDegrees, turned ? (orientation == .portrait ? -90 : 90) : 0)
                    XCTAssertEqual(screen.page(layout), screen.safe)
                    for (w, h) in [(720, 1280), (1920, 1080), (1904, 672), (4032, 756), (1, 1)] {
                        let rect = try XCTUnwrap(layout.pictureRect(videoWidth: w, videoHeight: h))
                        XCTAssertEqual(rect.width / rect.height, Double(w) / Double(h), accuracy: 0.0001)
                        XCTAssertTrue(
                            abs(rect.width - layout.width) < 0.001
                                || abs(rect.height - layout.height) < 0.001,
                            "不能同时在两轴留白：\(layout) \(rect)")
                        let placed = screen.place(layout, rect)
                        XCTAssertGreaterThanOrEqual(placed.left, screen.safe.left - 0.001)
                        XCTAssertGreaterThanOrEqual(placed.top, screen.safe.top - 0.001)
                        XCTAssertLessThanOrEqual(placed.right, screen.safe.right + 0.001)
                        XCTAssertLessThanOrEqual(placed.bottom, screen.safe.bottom + 0.001)
                    }
                }
            }
        }
    }

    /// 入口和旁白的字。
    func testTheEntryWordsInBothLanguages() {
        XCTAssertEqual(CastCopy.chineseSimplified.previewOperate, "操作")
        XCTAssertEqual(CastCopy.chineseSimplified.previewOperateLabel, "操作车载界面")
        XCTAssertEqual(CastCopy.english.previewOperate, "Control")
        XCTAssertEqual(CastCopy.english.previewOperateLabel, "Control the in-car interface")
        XCTAssertEqual(CastCopy.english.previewOperatingLabel, "In-car interface, control on")
        XCTAssertEqual(CastCopy.chineseSimplified.previewCollapse, "收起工具栏")
        XCTAssertEqual(CastCopy.chineseSimplified.previewExpand, "展开工具栏")
        XCTAssertEqual(CastCopy.english.previewCollapse, "Collapse controls")
        XCTAssertEqual(CastCopy.english.previewExpand, "Expand controls")
        XCTAssertTrue(CastCopy.chineseSimplified.previewMoveHint.contains("拖动"))
        XCTAssertTrue(CastCopy.english.previewMoveHint.contains("Drag"))
    }

    /// 卡片暂停时显示层留着最后一帧供卡片展示，但向模型报给「操作」页的必须是「本次播放已收到新画面」
    /// （视图与视图模型只在 Mac 上编，这里按接线钉住暂停/离屏复位与仅在入队成功时置位）。
    func testPausedPreviewDoesNotReportStaleFrameAsLiveToOperationPage() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let home = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/HomeView.swift"),
            encoding: .utf8)
        let live = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/LivePreviewView.swift"),
            encoding: .utf8)
        let viewModel = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/CastViewModel.swift"),
            encoding: .utf8)

        XCTAssertTrue(home.contains("let livePicture = model.livePicture(from: block)"))
        XCTAssertTrue(
            home.contains("hasPicture: $hasPicture, hasLivePicture: livePicture"),
            "暂停封面和活动显示层的新画面各用自己的标志")
        XCTAssertTrue(home.contains("hasPicture: livePicture.wrappedValue, from: block"))
        XCTAssertTrue(
            live.contains("if hasLivePicture { hasLivePicture = false }"),
            "LivePreviewView 暂停、不活动、清屏或离屏时须复位 hasLivePicture")
        let accepted = try XCTUnwrap(live.range(of: "if outcome == .enqueued {"))
        let dropped = try XCTUnwrap(live.range(of: "else if outcome == .droppedBackpressure {"))
        let recovering = try XCTUnwrap(live.range(of: "else if outcome == .recoveredFromFailure {"))
        XCTAssertTrue(
            live[accepted.upperBound..<dropped.lowerBound].contains(
                "model.canOperatePreview { hasLivePicture = true }"),
            "连接可用且新帧成功入队才能恢复实时画面")
        XCTAssertTrue(
            live[dropped.upperBound..<recovering.lowerBound].contains("hasLivePicture = false"),
            "显示层背压丢帧即暂停触控")
        XCTAssertTrue(viewModel.contains("cardPreviewPlaying = playing && preview != nil"))
        XCTAssertTrue(viewModel.contains("updateLivePicture(cardPreviewPlaying && hasPicture && !changed)"))
        XCTAssertTrue(
            viewModel.contains("!cardPreviewPlaying || cardPreview?.hasSameSurface(as: preview) != true"),
            "暂停后或切换目标后打开全屏须等新画面")
    }

    /// 屏上的那一幅不新鲜了，「实时画面」当场撤掉（视图只在 Mac 上编，这里按接线钉住）：
    /// - 取帧口说「不新鲜」（`PreviewEvent.stale`：被丢过帧之前排着的、上一条码流的）：撤掉；带着的那一帧照常
    ///   送去显示，可不许它把「实时画面」立回来。
    /// - 显示那一头说「接不上了」（`.lostReference`：这一帧建不出格式 / 样本）：撤掉，照「跟不上」去要一次
    ///   关键帧；连着几回都这样就退回暂停，不没完没了地要。
    func testThePreviewStopsBeingLiveWhenItsPictureIsStaleOrItsReferenceIsLost() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let live = try String(
            contentsOf: root.appendingPathComponent("Sources/AppUI/Views/LivePreviewView.swift"),
            encoding: .utf8)
        let stale = try XCTUnwrap(live.range(of: "case .stale(let old):"), "不新鲜的那一种要有它自己的一支")
        let cleared = try XCTUnwrap(live.range(of: "case .cleared:"))
        XCTAssertTrue(
            live[stale.upperBound..<cleared.lowerBound].contains(
                "if hasLivePicture { hasLivePicture = false }"),
            "收到「不新鲜」当场撤掉")
        XCTAssertTrue(
            live.contains("if live && !hasLivePicture && model.canOperatePreview { hasLivePicture = true }"),
            "不新鲜的那一帧画上去不算有了实时画面")

        let lost = try XCTUnwrap(
            live.range(of: "else if outcome == .lostReference {"), "「接不上了」不能照静默跳过办")
        let recovering = try XCTUnwrap(live.range(of: "else if outcome == .recoveredFromFailure {"))
        XCTAssertLessThan(lost.lowerBound, recovering.lowerBound)
        let branch = live[lost.upperBound..<recovering.lowerBound]
        XCTAssertTrue(branch.contains("if hasLivePicture { hasLivePicture = false }"), "当场撤下操作")
        XCTAssertTrue(branch.contains("model.previewFellBehind()"), "去要一次关键帧")
        XCTAssertTrue(
            branch.contains("consecutiveRecoveries >= Self.maxConsecutiveRecoveries"),
            "连着几回都接不上：退回暂停，不没完没了地要")
    }
}
