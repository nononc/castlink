#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import SwiftUI

/// 在预览上操作车载界面的那一页。几时开、几时收、屏上写哪几个字都在展示层
/// （`PreviewOperation`、`CastPresentation.previewOperation`），这里只画：
///
/// - 放在根视图最上面一层，黑底盖住整个屏（标签栏、导航栏都盖住）。
/// - 横放时控件在上沿，竖放时模式和切方向靠下。画面按比例放，触摸只在画面内生效。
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
                .rotationEffect(.degrees(layout.rotationDegrees))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .background(StageColor.backdrop.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        // 旋转后仍要把触控区域和两个模式留在安全区内。
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { model.closePreviewOperation() }
        // 「车机屏幕正在操作」那一句：每被挡一次从头数两秒
        .task(id: model.previewRefusals) {
            guard model.previewOperation.isBlockedByCar else { return }
            try? await Task.sleep(nanoseconds: UInt64(PreviewOperation.blockedNoticeSeconds * 1_000_000_000))
            if !Task.isCancelled { model.previewBlockedNoticeExpired() }
        }
    }

    private func stage(_ layout: PreviewStageLayout) -> some View {
        let width = layout.width - layout.padding.leading - layout.padding.trailing
        let compact = width < (upright ? 352 : 570)
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                bar(compact: compact)
                Spacer(minLength: 0)
                if upright {
                    HStack(spacing: compact ? 12 : 20) {
                        modes(compact: compact)
                        rotateButton(compact: compact)
                    }
                    .frame(height: CGFloat(PreviewStageLayout.handbarHeight))
                    .padding(.bottom, CGFloat(PreviewStageLayout.handbarBottom))
                }
            }
            .padding(
                EdgeInsets(
                    top: CGFloat(layout.padding.top), leading: CGFloat(layout.padding.leading),
                    bottom: CGFloat(layout.padding.bottom), trailing: CGFloat(layout.padding.trailing)))
            if let rect = layout.pictureRect(videoWidth: screen.width, videoHeight: screen.height) {
                let midX = CGFloat(rect.x + rect.width / 2)
                picture
                    .frame(width: CGFloat(rect.width), height: CGFloat(rect.height))
                    .position(x: midX, y: CGFloat(rect.y + rect.height / 2))
                guidance
                    .frame(width: max(0, CGFloat(width) - 26), height: upright ? 32 : 22, alignment: .top)
                    .position(
                        x: midX,
                        y: CGFloat(rect.y + rect.height + layout.hintGap) + (upright ? 16 : 11))
            }
        }
    }

    // MARK: 画面外的操作

    /// 「完成」始终在右上。竖屏把模式和旋转拆到下沿，避免小屏或英文里按钮只剩省略号。
    private func bar(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            carLabel.frame(maxWidth: .infinity, alignment: .leading)
            if !upright {
                modes(compact: compact)
                HStack(spacing: compact ? 6 : 10) {
                    rotateButton(compact: compact)
                    done
                }
                .frame(maxWidth: compact ? nil : .infinity, alignment: .trailing)
            } else {
                done
            }
        }
        .padding(.horizontal, upright ? 18 : 1)
        .padding(.bottom, upright ? 8 : 2)
        .frame(height: CGFloat(PreviewStageLayout.barHeight))
    }

    private var carLabel: some View {
        HStack(spacing: 9) {
            Circle().fill(screen.canSelectOperation ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    Text(screen.title)
                    Text(screen.status).castFont(14, weight: .medium).foregroundStyle(StageColor.secondary)
                }
                .fixedSize()
                Text(screen.title).lineLimit(1)
            }
        }
        .castFont(17, weight: .semibold)
        .foregroundStyle(.white)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(screen.title + model.copy.spokenPause + screen.status)
        .accessibilityAddTraits(.isHeader)
    }

    private var done: some View {
        Button(screen.doneTitle) { model.closePreviewOperation() }
            .buttonStyle(StageButtonStyle(prominent: true, width: 70))
            .fixedSize(horizontal: true, vertical: false)
    }

    private func rotateButton(compact: Bool) -> some View {
        Button {
            model.togglePreviewOrientation()
        } label: {
            ViewThatFits(in: .horizontal) {
                Label(screen.orientationTitle, systemImage: "rectangle.landscape.rotate")
                    .labelStyle(.titleAndIcon).fixedSize()
                Image(systemName: "rectangle.landscape.rotate")
            }
        }
        .buttonStyle(
            StageButtonStyle(prominent: false, width: compact ? 52 : upright ? 120 : 88, tall: upright)
        )
        .accessibilityLabel(screen.orientationTitle)
    }

    /// 「观看 / 操作」两段。
    private func modes(compact: Bool) -> some View {
        HStack(spacing: 0) {
            modeButton(.watching, title: screen.watchTitle, compact: compact)
            modeButton(.operating, title: screen.operateTitle, compact: compact)
        }
        .padding(3)
        .background(StageColor.control, in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private func modeButton(_ mode: PreviewOperation.Mode, title: String, compact: Bool) -> some View {
        let selected = screen.mode == mode
        let unavailable = mode == .operating && !screen.canSelectOperation
        let tint = mode == .watching ? StageColor.watch : StageColor.active
        return Button {
            model.selectPreviewMode(mode)
        } label: {
            Text(title).castFont(compact ? 14 : 16, weight: .semibold).lineLimit(1)
                .foregroundStyle(selected ? Color.white : StageColor.secondary)
                .padding(.horizontal, compact ? 8 : 10)
                .frame(minWidth: compact ? 56 : upright ? 90 : 84, minHeight: upright ? 48 : 44)
                .background(selected && !unavailable ? tint : Color.clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .opacity(unavailable ? 0.55 : 1)
        .accessibilityAddTraits(selected && !unavailable ? [.isSelected] : [])
    }

    // MARK: 画面

    private var guidance: some View {
        HStack(spacing: 7) {
            if screen.acceptsTouches {
                Image(systemName: "hand.tap").foregroundStyle(CastPalette.rgb(0x83b6ff))
                    .accessibilityHidden(true)
            }
            Text(screen.guidance)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.center)
        }
        .castFont(upright ? 15 : 14, weight: .medium)
        .foregroundStyle(model.previewOperation.isBlockedByCar ? Color.orange : StageColor.secondary)
        .allowsHitTesting(false)
    }

    private var picture: some View {
        let surface = RoundedRectangle(cornerRadius: upright ? 10 : 18)
        return ZStack {
            Color.black
            if model.showsPreview {
                PreviewBorrowedDisplay(link: model.previewDisplay)
            } else if let preview = model.castHome.operationPreview {
                FullScreenOnlyPreview(model: model, preview: preview)
            }
            if !screen.canSelectOperation {
                Color.black.opacity(0.72).allowsHitTesting(false)
                if let notice = screen.notice {
                    recoveryNotice(notice).allowsHitTesting(false)
                }
            }
            if screen.acceptsTouches {
                let generation = model.previewOperation.gestureGeneration
                PreviewTouchSurface(videoWidth: screen.width, videoHeight: screen.height) { touch in
                    model.previewTouch(touch, generation: generation)
                } stopped: {
                    model.previewTouchesReleased(generation: generation)
                }
                .id(generation)
            }
        }
        // 画面与触摸共用内轮廓，四角不伸出蓝框。边框只占画面外侧预留的 3 点。
        .clipShape(surface)
        .contentShape(surface)
        .overlay {
            if screen.acceptsTouches {
                RoundedRectangle(cornerRadius: upright ? 13 : 21)
                    .strokeBorder(StageColor.edge, lineWidth: 3)
                    .padding(-3)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pictureLabel)
        .accessibilityAddTraits(screen.acceptsTouches ? [.allowsDirectInteraction] : [.isImage])
    }

    private func recoveryNotice(_ notice: String) -> some View {
        VStack(spacing: 7) {
            if !upright {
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

/// 全屏下的「完成」和切方向。操作区始终在视频之外。
private struct StageButtonStyle: ButtonStyle {
    let prominent: Bool
    let width: CGFloat
    var tall = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .castFont(16, weight: .semibold).lineLimit(1)
            .foregroundStyle(prominent ? CastPalette.rgb(0x142039) : Color.white)
            .padding(.horizontal, 10)
            .frame(minWidth: width, minHeight: tall ? 52 : 46)
            .background(prominent ? CastPalette.rgb(0xf3f5fc) : StageColor.control, in: Capsule())
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.55 : 1)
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
