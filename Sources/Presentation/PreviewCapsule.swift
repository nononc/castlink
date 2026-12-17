/// 全屏预览上的操作条。位置用转向后的安全区坐标，和画面共用一个坐标系。
/// 拖动途中只平移；松手才决定吸哪条边、是否要把按钮改成竖排。
public struct PreviewCapsule: Sendable, Equatable {
    public let stage: PreviewStageLayout
    private let picture: PreviewRect?
    public let frame: PreviewRect
    public let isVertical: Bool
    public let isCollapsed: Bool

    static let inset = 2.0
    static let barWidth = 304.0
    static let barHeight = 52.0
    static let railWidth = 56.0
    static let railHeight = 258.0

    /// 收起后没挪过：展开回到原位。拖过小胶囊的，改在新位置展开。
    private var restore: PreviewRect?

    public init(in stage: PreviewStageLayout, picture: PreviewRect?) {
        let right = picture.map { stage.width - $0.x - $0.width } ?? 0
        let below = picture.map { stage.height - $0.y - $0.height } ?? 0
        let vertical = !stage.isPortrait && right >= PreviewStageLayout.sideRoom && stage.fitsVerticalControls
        // 横向悬浮时稍向右让开左下角的导航信息；留白够放时仍在正中。
        let floating = !stage.isPortrait && !vertical && below < PreviewStageLayout.bottomRoom
        let centerX =
            vertical
            ? stage.width - min(right / 2, Self.railWidth / 2 + 8) : stage.width / 2 + (floating ? 17 : 0)
        let centerY: Double
        if vertical {
            centerY = stage.height / 2
        } else if stage.isPortrait, let picture, below >= PreviewStageLayout.bottomRoom {
            centerY = min(
                stage.height - Self.barHeight / 2 - Self.inset,
                picture.y + picture.height + 32 + Self.barHeight / 2)
        } else {
            let margin = below >= PreviewStageLayout.bottomRoom ? Self.inset : 11
            centerY = stage.height - Self.barHeight / 2 - margin
        }
        self.init(stage, picture, centerX: centerX, centerY: centerY, vertical: vertical, collapsed: false)
    }

    private init(
        _ stage: PreviewStageLayout, _ picture: PreviewRect?, centerX: Double, centerY: Double,
        vertical: Bool, collapsed: Bool
    ) {
        self.stage = stage
        self.picture = picture
        isCollapsed = collapsed
        isVertical = stage.fitsVerticalControls && (vertical || stage.width < Self.barWidth + 2 * Self.inset)
        // 竖条只需 60 点的侧边留白。收起时不能反而比 56 点的竖条还宽。
        let w = collapsed ? (isVertical ? 50 : 70) : isVertical ? Self.railWidth : Self.barWidth
        let h = collapsed ? 50 : isVertical ? Self.railHeight : Self.barHeight
        let x = min(stage.width - w - Self.inset, max(Self.inset, centerX - w / 2))
        let y = min(stage.height - h - Self.inset, max(Self.inset, centerY - h / 2))
        frame = PreviewRect(x: x, y: y, width: w, height: h)
    }

    private var midX: Double { frame.x + frame.width / 2 }
    private var midY: Double { frame.y + frame.height / 2 }

    public func toggled() -> Self {
        if isCollapsed {
            return Self(
                stage, picture, centerX: restore.map { $0.x + $0.width / 2 } ?? midX,
                centerY: restore.map { $0.y + $0.height / 2 } ?? midY,
                vertical: isVertical, collapsed: false)
        }
        // 在图内收起时让开底部播放键。原本就停在黑边上时，不把小胶囊挪到画面中间。
        let overBottom =
            !stage.isPortrait && midY > stage.height * 2 / 3
            && (picture.map { frame.y < $0.y + $0.height } ?? false)
        let inset = overBottom ? 49.0 : 42.0
        let centerX = isVertical ? midX : (midX < stage.width / 2 ? inset : stage.width - inset)
        var small = Self(
            stage, picture, centerX: centerX,
            centerY: overBottom ? stage.height / 3 + 12 : midY, vertical: isVertical, collapsed: true)
        small.restore = frame
        return small
    }

    /// dx、dy 是从本次按下起算的总位移，不累计相邻两帧的差。
    public func moved(dx: Double, dy: Double, snap: Bool = false) -> Self {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return self }
        let moved = Self(
            stage, picture, centerX: midX + dx, centerY: midY + dy, vertical: isVertical,
            collapsed: isCollapsed)
        guard snap else { return moved }
        let side = min(moved.midX, stage.width - moved.midX) - frame.width / 2
        let end = min(moved.midY, stage.height - moved.midY) - frame.height / 2
        guard min(side, end) <= 24 else { return moved }
        if side < end {
            return Self(
                stage, picture, centerX: moved.midX < stage.width / 2 ? 0 : stage.width, centerY: moved.midY,
                vertical: !stage.isPortrait, collapsed: isCollapsed)
        }
        return Self(
            stage, picture, centerX: moved.midX, centerY: moved.midY < stage.height / 2 ? 0 : stage.height,
            vertical: false, collapsed: isCollapsed)
    }

    /// 触摸层的原点是画面的左上角，并不总是安全区的左上角。
    public func relative(to picture: PreviewRect) -> PreviewRect {
        PreviewRect(x: frame.x - picture.x, y: frame.y - picture.y, width: frame.width, height: frame.height)
    }
}
