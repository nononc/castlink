#if canImport(SwiftUI)
import CastLinkPresentation
import ImageIO
import SwiftUI

/// SwiftPM 把切图作为独立 PNG 打包。按资源名创建的 SwiftUI Image 在 Mac 上可能整幅透明。
/// 从模块的实际文件加载，逐帧做变换时复用同一张图。
@MainActor
private enum CastPNG {
    private static let cache = NSCache<NSString, CGImage>()

    static func image(_ name: String) -> Image {
        let key = name as NSString
        if let image = cache.object(forKey: key) { return Image(decorative: image, scale: 2) }
        guard let url = Bundle.module.url(forResource: name, withExtension: "png"),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return Image(decorative: name, bundle: .module)
        }
        cache.setObject(image, forKey: key)
        return Image(decorative: image, scale: 2)
    }
}

/// 两种插画共用 560 × 198 的画幅，透明边和阴影已经在切图里。原件与生成方法在 App/Design。
struct WelcomeArtwork: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        CastPNG.image(scheme == .dark ? "CastWelcome-Dark" : "CastWelcome")
            .resizable()
            .aspectRatio(560.0 / 198, contentMode: .fit)
            .accessibilityHidden(true)
    }
}

/// 动效只解释「手机 → 车机」，不代表连接进度。没有发现信号、减弱动态效果或离开前台时没有重播按钮。
struct CastArtwork: View {
    let signal: HomeDeck.Signal
    let replayLabel: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var start: Date?

    var body: some View {
        Group {
            if signal == .playable && !reduceMotion && phase == .active {
                Button {
                    start = Date()
                } label: {
                    if let start {
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                            SignalDrawing(seconds: context.date.timeIntervalSince(start))
                        }
                    } else {
                        SignalDrawing()
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(replayLabel)
                .task(id: start) {
                    guard start != nil else { return }
                    do {
                        try await Task.sleep(for: .milliseconds(1400))
                        start = nil
                    } catch {
                        // 离屏或再次点按：上一遍的计时不再管新的一遍。
                    }
                }
            } else {
                SignalDrawing().accessibilityHidden(true)
            }
        }
        .onAppear {
            if signal == .playable && !reduceMotion && phase == .active { start = Date() }
        }
        .onChange(of: phase) { if $0 != .active { start = nil } }
        .onChange(of: reduceMotion) { if $0 { start = nil } }
        .onChange(of: signal) { value in
            start = value == .playable && !reduceMotion && phase == .active ? Date() : nil
        }
        .onDisappear { start = nil }
    }
}

/// 动的只有手机上的投屏符号、三道波纹和车。底图撑住卡片高度，重播不触发列表重排。
struct SignalDrawing: View {
    var seconds: TimeInterval = 0
    @Environment(\.colorScheme) private var scheme

    private var theme: String { scheme == .dark ? "-Dark" : "" }

    var body: some View {
        CastPNG.image("CastDevices" + theme)
            .resizable()
            .aspectRatio(560.0 / 198, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let unit = proxy.size.width / 560
                    let send = pulse(0.27, radius: 0.27)
                    let receive = pulse(0.96, radius: 0.24)
                    part("CastPhone", 106, 93, 96, 84, unit)
                        .scaleEffect(1 + 0.12 * send, anchor: UnitPoint(x: 106.0 / 560, y: 93.0 / 198))
                        .offset(y: -3 * unit * send)
                    wave(1, 183, 46, 60, unit)
                    wave(2, 207, 50, 90, unit)
                    wave(3, 236, 60, 118, unit)
                    part("CastCar", 379, 95, 168, 128, unit)
                        .scaleEffect(1 + 0.04 * receive, anchor: UnitPoint(x: 379.0 / 560, y: 95.0 / 198))
                        .offset(y: unit * (-4 * receive + pulse(1.17, radius: 0.17)))
                }
            }
            .contentShape(Rectangle())
    }

    private func pulse(_ center: Double, radius: Double) -> CGFloat {
        let t = max(0, 1 - abs(seconds - center) / radius)
        return CGFloat(t * t * (3 - 2 * t))
    }

    private func wave(_ n: Int, _ x: CGFloat, _ w: CGFloat, _ h: CGFloat, _ unit: CGFloat) -> some View {
        let peak = 0.38 + Double(n - 1) * 0.17
        let fade = pulse(peak - 0.17, radius: 0.13) + 0.8 * pulse(peak + 0.22, radius: 0.23)
        return part("CastWave\(n)" + theme, x, 95, w, h, unit)
            .opacity(1 - Double(fade) * 0.78)
            .scaleEffect(
                1 + 0.09 * pulse(peak, radius: 0.16) - 0.18 * fade,
                anchor: UnitPoint(x: x / 560, y: 95.0 / 198))
    }

    private func part(
        _ name: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ unit: CGFloat
    ) -> some View {
        CastPNG.image(name)
            .resizable()
            .frame(width: w * unit, height: h * unit)
            .position(x: x * unit, y: y * unit)
    }
}
#endif
