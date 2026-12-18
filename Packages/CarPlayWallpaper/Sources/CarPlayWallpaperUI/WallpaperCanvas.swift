#if canImport(SwiftUI) && canImport(ImageIO)
import SwiftUI
import WallpaperEditing

/// 只画照片和夜色。预览和导出共用取景算法，分别传入各自的画幅。
struct WallpaperCanvas: View {
    let photo: CGImage
    let size: CanvasSize
    let framing: Framing
    let shade: Double
    var outputSize: CanvasSize?

    var body: some View {
        GeometryReader { proxy in
            let placement = framing.placement(
                source: CGSize(width: photo.width, height: photo.height), canvas: size,
                viewport: proxy.size, through: outputSize)
            Image(decorative: photo, scale: 1, orientation: .up)
                .resizable()
                .interpolation(.high)
                .frame(width: placement.width, height: placement.height)
                .position(x: placement.midX, y: placement.midY)
        }
        .aspectRatio(size.aspect, contentMode: .fit)
        .overlay(Color(.sRGB, red: 7 / 255, green: 22 / 255, blue: 52 / 255, opacity: shade))
        .clipped()
    }
}

struct WallpaperCrop: View {
    let photo: CGImage
    let size: CanvasSize
    let copy: StudioCopy
    let look: WallpaperLook
    let shade: Double
    let showsGuide: Bool
    @Binding var framing: Framing
    var outputSize: CanvasSize?
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1

    private var source: CGSize { CGSize(width: photo.width, height: photo.height) }

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            WallpaperCanvas(
                photo: photo, size: size, framing: crop(drag, magnification, in: viewport),
                shade: shade, outputSize: outputSize
            )
            .overlay {
                if showsGuide { ScreenGuide() }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .simultaneously(
                        with: MagnificationGesture()
                            .updating($magnification) { value, state, _ in state = value }
                    )
                    .onEnded { value in
                        let distance = value.first?.translation ?? .zero
                        framing = crop(distance, value.second ?? 1, in: viewport)
                    }
            )
        }
        .aspectRatio(size.aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(copy.look(look)), \(size.label)")
        .accessibilityValue(framing.zoom.formatted(.number.precision(.fractionLength(1))) + "×")
        .accessibilityAdjustableAction { direction in
            let step: Double = direction == .increment ? 0.1 : -0.1
            framing = framing.zoomed(to: framing.zoom + step)
        }
        .accessibilityAction(named: Text(copy.moveLeft)) { move(x: -0.1, y: 0) }
        .accessibilityAction(named: Text(copy.moveRight)) { move(x: 0.1, y: 0) }
        .accessibilityAction(named: Text(copy.moveUp)) { move(x: 0, y: -0.1) }
        .accessibilityAction(named: Text(copy.moveDown)) { move(x: 0, y: 0.1) }
    }

    private func crop(_ drag: CGSize, _ scale: CGFloat, in viewport: CGSize) -> Framing {
        framing.adjusted(
            drag: drag, magnification: Double(scale), viewport: viewport,
            source: source, canvas: size, through: outputSize)
    }

    private func move(x: Double, y: Double) {
        framing = framing.moved(x: x, y: y, source: source, canvas: size, through: outputSize)
    }
}

/// 车机图标只用于判断遮挡。尺寸随画布变化，不占手势、读屏或导出内容。
struct ScreenGuide: View {
    private let symbols = [
        "phone.fill", "music.note", "map.fill", "message.fill",
        "play.fill", "calendar", "mic.fill", "gearshape.fill",
    ]
    private let colors: [Color] = [.green, .pink, .blue, .green, .red, .orange, .purple, .gray]

    var body: some View {
        GeometryReader { proxy in
            let unit = min(proxy.size.height / 4.9, proxy.size.width / 8.8)
            HStack(spacing: 0) {
                VStack(spacing: unit * 0.24) {
                    Text("9:41").font(.system(size: unit * 0.31, weight: .bold))
                    ForEach(["map.fill", "music.note", "phone.fill"], id: \.self) { icon in
                        Image(systemName: icon).font(.system(size: unit * 0.41))
                    }
                }
                .frame(width: unit * 1.15)
                .frame(maxHeight: .infinity)
                .background(.black.opacity(0.52))

                VStack(spacing: unit * 0.5) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<4, id: \.self) { index in
                                let offset = row * 4 + index
                                Image(systemName: symbols[offset])
                                    .font(.system(size: unit * 0.48, weight: .medium))
                                    .frame(width: unit, height: unit)
                                    .background(
                                        colors[offset].gradient,
                                        in: RoundedRectangle(cornerRadius: unit * 0.25, style: .continuous)
                                    )
                                    .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .padding(.horizontal, unit * 0.36)
            }
        }
        .foregroundStyle(.white)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
