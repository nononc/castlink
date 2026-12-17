#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 在预览上操作车载界面的那一页。几时开、几时收、屏上写哪几个字都在展示层
/// （`PreviewOperation`、`CastPresentation.previewOperation`），这里只画：
///
/// - 放在根视图最上面一层，黑底盖住整个屏（标签栏、导航栏都盖住）。
/// - 画面等比撑满安全区的一边。半透明工具栏优先停在空白处，拖动不会改变画面或把手势交给车机。
/// - 要横屏而手机竖着拿时，把这一整块转 90°（`PreviewStageLayout`）——用户多半开着方向锁，不靠转手机。收触摸的那一层
///   跟着一起转，系统交来的位置已经是它自己坐标系里的，所以换算那一头不用知道方向。
/// - 首页有预览时复用同一个显示层（`PreviewDisplayLink`）；首页小图关着时，只在这一页订阅画面。
/// - 这一页里没有「停止投屏」（按偏就停了），也没有暂停。
@MainActor
struct PreviewOperationLayer: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        if let screen = model.previewOperationScreen {
            PreviewOperationView(model: model, screen: screen)
        }
    }
}

private enum StageColor {
    static let backdrop = CastPalette.rgb(0x090e16)
    static let control = CastPalette.rgb(0x222d3d)
    static let watch = CastPalette.rgb(0x42536b)
    static let active = CastPalette.rgb(0x186cec)
    static let edge = CastPalette.rgb(0x418fff)
    static let secondary = CastPalette.rgb(0xc4d1e4)
}

@MainActor
struct PreviewOperationView: View {
    @ObservedObject var model: CastViewModel
    let screen: PreviewOperationScreen
    private var upright: Bool { screen.orientation == .portrait }
    @Namespace private var stageSpace
    @State private var parked: PreviewCapsule?
    @GestureState private var translation = CGSize.zero
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        // 这个框留在安全区里：`size` 是安全区里的宽高，这一页整个摆在它里面（转过来也是）；铺到屏四边的只有下面
        // 那一层黑底。**别给这个框加 `ignoresSafeArea()`**：加了之后它的 `safeAreaInsets` 四边全是 0（SwiftUI 就是
        // 这样）。原来是那样写的、又拿那四个 0 去让开状态栏，结果竖放时上面那一排落在状态栏和摄像头那一条里，
        // 真机上点不到。
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let layout = PreviewStageLayout(
                safeWidth: Double(proxy.size.width), safeHeight: Double(proxy.size.height),
                safeArea: PreviewStageLayout.Insets(
                    top: Double(insets.top), leading: Double(insets.leading), bottom: Double(insets.bottom),
                    trailing: Double(insets.trailing)),
                orientation: screen.orientation)
            stage(layout)
                .frame(width: CGFloat(layout.width), height: CGFloat(layout.height))
                .coordinateSpace(name: stageSpace)
                .rotationEffect(.degrees(layout.rotationDegrees))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                .onChange(of: layout) { _ in parked = nil }
        }
        .background(StageColor.backdrop.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        // 旋转后仍要把触控区域和两个模式留在安全区内。
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { model.closePreviewOperation() }
        // 中断或车机接管时，把「操作」重新露出来，避免停在中央的胶囊挡住恢复提示。
        .onChange(of: screen.notice != nil) { showing in
            if showing { parked = nil }
        }
        .task(id: model.previewRecoveryNoticeID) { [id = model.previewRecoveryNoticeID] in
            guard let id else { return }
            try? await Task.sleep(for: .seconds(PreviewOperation.recoveryNoticeSeconds))
            if !Task.isCancelled { model.previewRecoveryNoticeExpired(id) }
        }
        // 「车机屏幕正在操作」那一句：每被挡一次从头数两秒
        .task(id: model.previewRefusals) {
            guard model.previewOperation.isBlockedByCar else { return }
            try? await Task.sleep(nanoseconds: UInt64(PreviewOperation.blockedNoticeSeconds * 1_000_000_000))
            if !Task.isCancelled { model.previewBlockedNoticeExpired() }
        }
    }

    private func stage(_ layout: PreviewStageLayout) -> some View {
        let rect = layout.pictureRect(videoWidth: screen.width, videoHeight: screen.height)
        let start =
            parked.flatMap { $0.stage == layout ? $0 : nil } ?? PreviewCapsule(in: layout, picture: rect)
        let dock = start.moved(dx: translation.width, dy: translation.height)
        let frame = dock.frame
        return ZStack(alignment: .topLeading) {
            if let rect {
                picture(excluding: dock.relative(to: rect))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.x + rect.width / 2, y: rect.y + rect.height / 2)
            }
            controls(start)
                .frame(width: frame.width, height: frame.height)
                .background {
                    if reduceTransparency {
                        Capsule().fill(StageColor.control)
                    } else {
                        Capsule().fill(.thinMaterial)
                            .overlay(Capsule().fill(StageColor.control.opacity(0.55)))
                    }
                }
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.8).allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                .position(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
        }
    }

    // MARK: 悬浮工具栏

    @ViewBuilder
    private func controls(_ dock: PreviewCapsule) -> some View {
        if dock.isCollapsed {
            grip(dock)
        } else {
            let rail = dock.isVertical
            let stack = rail ? AnyLayout(VStackLayout(spacing: 1)) : AnyLayout(HStackLayout(spacing: 0))
            stack {
                grip(dock)
                modeButton(.watching, title: screen.watchTitle, symbol: "eye", rail: rail)
                modeButton(.operating, title: screen.operateTitle, symbol: "hand.tap", rail: rail)
                Rectangle().fill(.white.opacity(0.22))
                    .frame(width: rail ? 26 : 1, height: rail ? 1 : 26)
                    .padding(rail ? .vertical : .horizontal, 5)
                Button {
                    model.togglePreviewOrientation()
                } label: {
                    toolLabel(
                        screen.orientationTitle, symbol: "rectangle.landscape.rotate", rail: rail, row: .icon)
                }
                .accessibilityLabel(screen.orientationTitle)
                Button {
                    model.closePreviewOperation()
                } label: {
                    toolLabel(screen.doneTitle, symbol: "checkmark", rail: rail, row: .title)
                }
                .accessibilityHint(model.copy.previewExitHint)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .padding(rail ? .bottom : .trailing, 6)
        }
    }

    /// 坐标空间固定在整块安全区，不随手柄走。取消时 GestureState 自动还原，松手才保存最终位置。
    private func grip(_ dock: PreviewCapsule) -> some View {
        let drag = DragGesture(minimumDistance: 4, coordinateSpace: .named(stageSpace))
            .updating($translation) { value, offset, _ in offset = value.translation }
            .onEnded { value in
                parked = dock.moved(dx: value.translation.width, dy: value.translation.height, snap: true)
            }
        return Group {
            if dock.isCollapsed {
                HStack(spacing: 6) {
                    Image(systemName: screen.acceptsTouches ? "hand.tap" : "eye")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 40, height: 40)
                        .background(
                            screen.acceptsTouches ? StageColor.active : StageColor.watch, in: Circle())
                    if !dock.isVertical {
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    }
                }
                .frame(width: dock.frame.width, height: dock.frame.height)
            } else {
                HStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 4, height: 4) }
                        }
                    }
                }
                .rotationEffect(.degrees(dock.isVertical ? 90 : 0))
                .foregroundStyle(StageColor.secondary)
                .frame(width: 44, height: 44)
            }
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .gesture(drag.exclusively(before: TapGesture().onEnded { parked = dock.toggled() }))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dock.isCollapsed ? model.copy.previewExpand : model.copy.previewCollapse)
        .accessibilityValue(screen.title + model.copy.spokenPause + screen.status)
        .accessibilityHint(model.copy.previewMoveHint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { parked = dock.toggled() }
    }

    private func modeButton(
        _ mode: PreviewOperation.Mode, title: String, symbol: String, rail: Bool
    ) -> some View {
        let selected = screen.mode == mode
        let unavailable = mode == .operating && !screen.canSelectOperation
        let tint = mode == .watching ? StageColor.watch : StageColor.active
        return Button {
            model.selectPreviewMode(mode)
        } label: {
            toolLabel(title, symbol: symbol, rail: rail, row: .both)
                .background(
                    selected && !unavailable ? tint : Color.clear,
                    in: RoundedRectangle(cornerRadius: rail ? 19 : 22, style: .continuous))
        }
        .accessibilityLabel(title)
        .disabled(unavailable)
        .opacity(unavailable ? 0.55 : 1)
        .accessibilityAddTraits(selected && !unavailable ? [.isSelected] : [])
    }

    private enum RowLabel { case icon, title, both }

    private func toolLabel(_ title: String, symbol: String, rail: Bool, row: RowLabel) -> some View {
        let stack = rail ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 5))
        return stack {
            if rail || row != .title {
                Image(systemName: symbol).font(.system(size: rail ? 18 : 19, weight: .medium))
                    .accessibilityHidden(true)
            }
            if rail || row != .icon {
                Text(title).castFont(rail ? 11.5 : 15, weight: .semibold)
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
        }
        .padding(.horizontal, rail ? 2 : 4)
        .frame(width: rail ? 48 : row == .both ? 76 : 45.5, height: rail ? 48 : 44)
        .contentShape(Rectangle())
    }

    // MARK: 画面

    private func picture(excluding controls: PreviewRect) -> some View {
        ZStack {
            Color.black
            if model.showsPreview {
                PreviewBorrowedDisplay(link: model.previewDisplay)
            } else if let preview = model.castHome.operationPreview {
                FullScreenOnlyPreview(model: model, preview: preview)
            }
            if !screen.canSelectOperation {
                Color.black.opacity(0.72).allowsHitTesting(false)
            }
            if let notice = screen.notice {
                recoveryNotice(notice).allowsHitTesting(false)
            }
            if screen.acceptsTouches {
                let generation = model.previewOperation.gestureGeneration
                PreviewTouchSurface(videoWidth: screen.width, videoHeight: screen.height, controls: controls)
                { touch in
                    model.previewTouch(touch, generation: generation)
                } stopped: {
                    model.previewTouchesReleased(generation: generation)
                }
                .id(generation)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .overlay {
            if screen.acceptsTouches {
                Rectangle().strokeBorder(StageColor.edge, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pictureLabel)
        .accessibilityHint(screen.notice == nil ? screen.guidance : "")
        .accessibilityAddTraits(screen.acceptsTouches ? [.allowsDirectInteraction] : [.isImage])
    }

    private func recoveryNotice(_ notice: String) -> some View {
        VStack(spacing: 7) {
            if !upright && !screen.canSelectOperation {
                Image(systemName: "arrow.clockwise").font(.title2).foregroundStyle(StageColor.secondary)
            }
            Text(notice).castFont(upright ? 16 : 19, weight: .semibold)
            if let hint = screen.touchNotice {
                Text(hint).castFont(14).foregroundStyle(StageColor.secondary)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.75)
        .padding(.horizontal, 16)
        .padding(.vertical, upright ? 8 : 18)
        .background(CastPalette.rgb(0x182233), in: RoundedRectangle(cornerRadius: 21))
        .padding(6)
    }

    /// 旁白读画面那一块：平常只说它是什么；上面挂着一句的时候接着读那一句。
    private var pictureLabel: String {
        [screen.pictureLabel, screen.notice, screen.touchNotice]
            .compactMap { $0 }.joined(separator: model.copy.spokenPause)
    }
}

/// 设置里关了小图时，显示层跟随全屏页出现和收起。退出后不留后台解码，也不改首页开关。
@MainActor
private struct FullScreenOnlyPreview: View {
    @ObservedObject var model: CastViewModel
    let preview: CastPreview
    @State private var block = UUID()
    @State private var playing = true
    @State private var hasPicture = false

    var body: some View {
        let live = model.livePicture(from: block)
        LivePreviewView(model: model, hasPicture: $hasPicture, hasLivePicture: live, isPlaying: $playing)
            .onAppear {
                model.attachCardPreview(preview, playing: true, from: block)
            }
            .onChange(of: preview) { target in
                model.cardPreviewChanged(target, playing: playing, hasPicture: live.wrappedValue, from: block)
            }
            .onChange(of: playing) { active in
                if !active { model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: block) }
            }
            .onDisappear { model.cardPreviewChanged(nil, playing: false, hasPicture: false, from: block) }
    }
}

/// 整屏操作时系统那几样，加在根视图上（这一页自己是根视图里的一层，它说的话系统不一定听）：横放时收起状态栏
/// （它还在竖着的位置上）；底下那一条横条调暗；从屏幕边上划的系统手势要划两次——操作车载界面时手指常到边上。
struct PreviewOperationChrome: ViewModifier {
    /// 整屏那一页此刻的样子；没开着为 nil。
    let screen: PreviewOperationScreen?

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .statusBarHidden(screen?.orientation == .landscape)
            .persistentSystemOverlays(screen == nil ? .automatic : .hidden)
            .defersSystemGestures(on: screen == nil ? [] : .all)
        #else
        content
        #endif
    }
}
#endif
