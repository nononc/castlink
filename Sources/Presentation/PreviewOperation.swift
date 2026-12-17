import CastLinkAppCore
import CastLinkCore

/// 在手机的预览上操作车载界面的那一页：从首页卡片预览下方的「全屏操作」点开，
/// 整屏显示同一幅画面。观看、操作、切换方向和完成都在一条可移动的胶囊里。
///
/// 这里只管这一页此刻是什么样、几时该替用户把还按着的手指放开、几时自己收起。画它的是 `CastLinkAppUI`
/// （`PreviewOperationView`），把触摸换成画面里的位置的是 `PreviewTouchMapper`，送进车载界面的是控制器。
///
/// 几条定下来的规矩：
/// - 卡片里的预览照旧只管显示 / 暂停，不接触摸；要操作就点开这一页（卡片里按钮只有十几点大、和首页的滚动抢手势）。
/// - 这一页里不放「停止投屏」（按偏就停了），也没有暂停：「观看」时轻点画面什么都不做。
/// - 点「完成」回到卡片，预览接着显示。
/// - 预览停了（退到后台、锁屏、连着恢复不过来）或者这一次投屏收场了：这一页跟着收起，不记着「刚才在操作」。
/// - 断了在重连、等网络、车机切走时这一页不收，旧画面只供辨认。新画面出现后先观看，再由用户选择是否操作。
public struct PreviewOperation: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// 只看：触摸不送进车载界面。
        case watching
        /// 画面上的触摸送进车载界面。
        case operating
    }

    /// 画面按哪个方向摆。和手机此刻怎么拿着无关：用户多半开着方向锁，所以靠按钮切，不靠转手机。
    public enum Orientation: Sendable, Equatable {
        case landscape
        case portrait
    }

    public private(set) var isOpen = false
    public private(set) var mode: Mode = .operating
    /// 头一次点开是横屏（车载界面是宽的，竖着放按钮只有十几点大）；之后留着用户上一次选的，这个进程里一直记着。
    public private(set) var orientation: Orientation = .landscape
    /// 最近一次按下被车机那一头挡掉了（车机屏幕上有人正在操作，同一时刻只让先按下的一头操作）：屏上说一句。
    /// 过了 `blockedNoticeSeconds` 或者重新选择「操作」就撤掉。
    public private(set) var isBlockedByCar = false
    /// 正在操作时丢过画面。等到新画面后也先观看，用户重新选「操作」再接收触摸。
    public private(set) var needsConfirmation = false
    /// 只管恢复后的短提示。撤提示不等于获得操作权，也不改变手势归属。
    public private(set) var recoveryNoticeID: UInt?
    /// UIKit 拆掉旧手势层时可能晚于新层接收第一根手指；即使复用了槽号也不能交叉取消。
    public private(set) var gestureGeneration: UInt = 0

    /// 「车机屏幕正在操作」那一句留多久（计时在 `CastViewModel`）。
    public static let blockedNoticeSeconds = 2.0
    public static let recoveryNoticeSeconds = 2.0

    public init() {}

    /// 主动点「全屏操作」后等本次播放的新画面；中断后不再自动进入操作。
    public mutating func open() {
        gestureGeneration &+= 1
        isOpen = true
        mode = .operating
        isBlockedByCar = false
        needsConfirmation = false
        recoveryNoticeID = nil
    }

    /// 正在操作时画面中断，立刻撤下手势。原本选了「观看」的人恢复后仍只观看。
    @discardableResult
    public mutating func pictureInterrupted() -> Bool {
        guard isOpen, mode == .operating else { return false }
        needsConfirmation = true
        let releases = select(.watching)
        recoveryNoticeID = gestureGeneration
        return releases
    }

    /// 「观看 / 操作」两段。
    /// - Returns: 要不要替用户把还按着的手指放开（从「操作」切走的那一下）。
    @discardableResult
    public mutating func select(_ mode: Mode) -> Bool {
        guard isOpen else { return false }
        recoveryNoticeID = nil
        guard self.mode != mode else { return false }
        gestureGeneration &+= 1
        let releases = self.mode == .operating
        self.mode = mode
        if mode == .operating { needsConfirmation = false }
        isBlockedByCar = false
        return releases
    }

    /// 切横竖。画面那一块要转过去，转的那一下手指底下的东西全变了。
    /// - Returns: 要不要把还按着的手指放开（正在操作时）。
    @discardableResult
    public mutating func toggleOrientation() -> Bool {
        guard isOpen else { return false }
        gestureGeneration &+= 1
        orientation = orientation == .landscape ? .portrait : .landscape
        return mode == .operating
    }

    /// 收起：点了「完成」；预览停了；这一次投屏收场了。没开着就什么都不做。
    /// - Returns: 要不要把还按着的手指放开（收起的那一刻正在操作）。
    @discardableResult
    public mutating func close() -> Bool {
        guard isOpen else { return false }
        gestureGeneration &+= 1
        let releases = mode == .operating
        isOpen = false
        isBlockedByCar = false
        needsConfirmation = false
        recoveryNoticeID = nil
        return releases
    }

    /// 车机屏幕上有人正按着。这一回没拿到操作权，继续观看，手势层和蓝框一起撤掉。
    public mutating func pressRefused() {
        guard isOpen, mode == .operating else { return }
        select(.watching)
        isBlockedByCar = true
    }

    /// 「车机屏幕正在操作」那一句到点了。
    public mutating func blockedNoticeExpired() {
        isBlockedByCar = false
    }

    /// 此刻画面上的触摸送不送进车载界面：这一页开着、选的是「操作」、预览上正显示着画面（人看不到当前的画面就不该让他点）。
    public func acceptsTouches(hasPicture: Bool) -> Bool {
        isOpen && mode == .operating && hasPicture
    }
}

/// 整屏操作那一页要画的东西。
public struct PreviewOperationScreen: Sendable, Equatable {
    /// 车机的名字。不带分辨率，也不写「操作中」。
    public let title: String
    public let status: String
    /// 画面的辅助说明。蓝框和「触摸会传到车机」只能同时出现。
    public let guidance: String
    public let watchTitle: String
    public let operateTitle: String
    public let mode: PreviewOperation.Mode
    public let orientation: PreviewOperation.Orientation
    /// 切方向的那个按钮：写的是点了之后变成什么（横放时写「竖屏」）。
    public let orientationTitle: String
    public let doneTitle: String
    /// 画面那一块上的一句：还没出画时「正在接收画面」；不在出画面时（断了在重连、等网络）首页那一行的那一句；
    /// 按下被车机挡掉时「车机屏幕正在操作」；平时没有。
    public let notice: String?
    /// 旧画面还能看见时，明确告诉用户当前不能操作。
    public let touchNotice: String?
    /// 此刻在出画面：名字前面的点是绿色的。断了在重连、等网络、在请手机回来时不是。
    public let isLive: Bool
    /// 会话正在传输且本机已接到新画面。观看时可以切到操作，但不转发触摸。
    public let canSelectOperation: Bool
    /// 画面上的触摸此刻送不送进车载界面。
    public let acceptsTouches: Bool
    /// 画面的宽高（像素），只用来定比例；按比例放、不拉伸，放不满的地方留黑。
    public let width: Int
    public let height: Int
    /// 旁白读画面那一块的话。
    public let pictureLabel: String
}

/// 方向锁开着也能切横竖：把画面、触摸层和胶囊当作同一块转动。
/// 坐标都相对于转向后的安全区。只转宽高，不把摄像头一侧的留白又扣到另一侧。
public struct PreviewStageLayout: Sendable, Equatable {
    public struct Insets: Sendable, Equatable {
        public var top: Double
        public var leading: Double
        public var bottom: Double
        public var trailing: Double

        public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
            self.top = top
            self.leading = leading
            self.bottom = bottom
            self.trailing = trailing
        }
    }

    public let isPortrait: Bool

    /// 这一页自己的宽高（转之前的）：横屏时宽的那一边是安全区的长边。
    public let width: Double
    public let height: Double
    /// 顺时针转多少度：0、90（手机竖着、要横屏）、−90（手机横着、要竖屏）。
    public let rotationDegrees: Double

    /// - Parameters:
    ///   - safeWidth / safeHeight: 安全区里此刻的宽高（界面坐标）。
    ///   - safeArea: 只用于判断系统界面方向；四边全给 0 也不出安全区。
    public init(
        safeWidth: Double, safeHeight: Double, safeArea: Insets = Insets(),
        orientation: PreviewOperation.Orientation
    ) {
        let interfaceIsLandscape =
            safeWidth + safeArea.leading + safeArea.trailing > safeHeight + safeArea.top + safeArea.bottom
        isPortrait = orientation == .portrait
        let turn = interfaceIsLandscape == isPortrait
        width = turn ? safeHeight : safeWidth
        height = turn ? safeWidth : safeHeight
        rotationDegrees = turn ? (isPortrait ? -90 : 90) : 0
    }

    // 胶囊和两边各 2 点。空白足够就用，不够就悬浮，不会反过来挤小画面。
    static let sideRoom = PreviewCapsule.railWidth + 2 * PreviewCapsule.inset
    static let bottomRoom = PreviewCapsule.barHeight + 2 * PreviewCapsule.inset
    var fitsVerticalControls: Bool { height >= PreviewCapsule.railHeight + 2 * PreviewCapsule.inset }

    /// 先等比放到一边贴齐。两条窄黑边合起来能放下胶囊时，只平移、不缩小。
    /// 是否可操作、胶囊的拖动和收起均不影响触摸坐标。
    public func pictureRect(videoWidth: Int, videoHeight: Int) -> PreviewRect? {
        let geometry = PreviewGeometry(
            containerWidth: width, containerHeight: height,
            videoWidth: Double(videoWidth), videoHeight: Double(videoHeight))
        guard let picture = geometry.contentRect else { return nil }
        let combineSides =
            fitsVerticalControls && !isPortrait && width - picture.width >= Self.sideRoom
            && picture.x < Self.sideRoom
        let spare = height - picture.height
        return PreviewRect(
            x: combineSides ? 0 : picture.x,
            y: spare >= Self.bottomRoom ? min(picture.y, spare - Self.bottomRoom) : picture.y,
            width: picture.width, height: picture.height)
    }
}

extension CastPresentation {
    /// 画面可能仍在显示层里，但车机已切走、断线、或手机正在切换网络。此时不再允许操作。
    public static func canOperatePreview(_ snapshot: CastSnapshot) -> Bool {
        guard let session = snapshot.session, case .streaming = session.phase, session.presence == .presenting
        else { return false }
        let activity = session.sourceActivity
        return !activity.isRecallingPhone && !activity.isSwitchingWiFi && !activity.isReconnectingWiFi
    }

    /// 整屏操作那一页。没开着或没有投屏画面尺寸时为 nil。
    public func previewOperation(
        _ operation: PreviewOperation, preview: CastPreview?, snapshot: CastSnapshot, hasPicture: Bool
    ) -> PreviewOperationScreen? {
        guard operation.isOpen, let preview, let session = snapshot.session else { return nil }
        let live = Self.canOperatePreview(snapshot)
        let accepts = live && operation.acceptsTouches(hasPicture: hasPicture)
        let notice: String?
        var touchNotice: String?
        if session.presence == .recovering, case .streaming = session.phase,
            !session.sourceActivity.isRecallingPhone
        {
            notice = copy.previewRestoring
        } else if !live {
            notice = status(of: session).title
            touchNotice = copy.previewTouchPaused
        } else if !hasPicture {
            notice = copy.previewWaiting
            if operation.needsConfirmation { touchNotice = copy.previewTouchPaused }
        } else if operation.recoveryNoticeID != nil {
            notice = copy.previewUpdated
        } else if operation.isBlockedByCar {
            notice = copy.previewBlockedByCar
            touchNotice = copy.previewCarHasControl
        } else {
            notice = nil
        }
        let statusText: String
        if operation.isBlockedByCar {
            statusText = copy.previewCarPriority
        } else if !live && session.presence != .away {
            statusText = copy.shortReconnecting
        } else {
            statusText = status(of: session).title
        }
        let guidance: String
        if !live || !hasPicture {
            guidance = copy.previewExitHint
        } else if let notice {
            guidance = touchNotice ?? notice
        } else {
            guidance = accepts ? copy.previewControlHint : copy.previewWatchHint
        }
        return PreviewOperationScreen(
            title: displayName(of: session.peer), status: statusText, guidance: guidance,
            watchTitle: copy.previewWatch,
            operateTitle: copy.previewOperate, mode: live ? operation.mode : .watching,
            orientation: operation.orientation,
            orientationTitle: operation.orientation == .landscape
                ? copy.previewPortrait : copy.previewLandscape,
            doneTitle: copy.previewDone, notice: notice, touchNotice: touchNotice,
            isLive: live, canSelectOperation: live && hasPicture, acceptsTouches: accepts,
            width: preview.width, height: preview.height,
            pictureLabel: accepts ? copy.previewOperatingLabel : copy.previewLabel)
    }
}
