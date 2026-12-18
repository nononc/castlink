import Foundation

#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// 日夜两张图共用的横向画布。先限制尺寸，再分配内存。
package struct CanvasSize: Codable, Equatable, Hashable, Sendable {
    package let width: Int
    package let height: Int
    package var aspect: Double { Double(width) / Double(height) }
    package var label: String { "\(width) × \(height)" }

    package init?(width: Int, height: Int) {
        guard (320...4096).contains(width), (240...2160).contains(height),
            height <= width, width <= 4 * height
        else { return nil }
        self.init(width, height)
    }

    /// 供真实系统 `.cpbitmap` 槽位裁剪使用：覆盖竖屏、超宽屏及任意合法车机分辨率（1...16384），保证预览与编码一致。
    package static func slotCanvas(width: Int, height: Int) -> CanvasSize? {
        guard (1...16_384).contains(width), (1...16_384).contains(height) else { return nil }
        return CanvasSize(width, height)
    }

    private init(_ width: Int, _ height: Int) {
        self.width = width
        self.height = height
    }

    package static let standard = CanvasSize(1920, 1080)
    package static let wide = CanvasSize(1920, 960)
    package static let panoramic = CanvasSize(1904, 672)
    package static let presets = [standard, wide, panoramic, CanvasSize(1280, 720)]

    package static func options(including suggestion: CanvasSize?) -> [CanvasSize] {
        guard let suggestion, !presets.contains(suggestion) else { return presets }
        return [suggestion] + presets
    }
}

/// 以正向照片左上为原点，记录相对中心和缩放，不依赖屏幕点数或缩略图尺寸。1 倍恰好填满。
package struct Framing: Codable, Equatable, Sendable {
    package let x: Double
    package let y: Double
    package let zoom: Double

    package init(x: Double = 0.5, y: Double = 0.5, zoom: Double = 1) {
        self.x = x.isFinite ? min(1, max(0, x)) : 0.5
        self.y = y.isFinite ? min(1, max(0, y)) : 0.5
        self.zoom = zoom.isFinite ? min(5, max(1, zoom)) : 1
    }

    /// A vehicle sees the finished image, not pixels that were discarded during export.
    /// Both rectangles stay in source photo coordinates; no intermediate bitmap is needed.
    package func window(source: CGSize, canvas: CanvasSize, through output: CanvasSize? = nil) -> CGRect {
        guard source.width > 0, source.height > 0 else { return .zero }
        let target = output ?? canvas
        let width = min(source.width, source.height * target.aspect) / zoom
        let height = width / target.aspect
        let file = CGRect(
            x: min(max(0, source.width * x - width / 2), max(0, source.width - width)),
            y: min(max(0, source.height * y - height / 2), max(0, source.height - height)),
            width: width, height: height)
        guard !target.hasSameAspect(as: canvas) else { return file }
        let visibleWidth = min(file.width, file.height * canvas.aspect)
        let visibleHeight = visibleWidth / canvas.aspect
        return CGRect(
            x: file.midX - visibleWidth / 2, y: file.midY - visibleHeight / 2,
            width: visibleWidth, height: visibleHeight)
    }

    /// 拖动量按画布宽高折算。中心以实际可见范围为准，拖到边缘再往回移时不会卡住。
    package func moved(
        x dx: Double, y dy: Double, source: CGSize, canvas: CanvasSize, through output: CanvasSize? = nil
    ) -> Self {
        let rect = window(source: source, canvas: canvas, through: output)
        guard !rect.isEmpty else { return self }
        let candidate = Framing(
            x: (rect.midX - dx * rect.width) / source.width,
            y: (rect.midY - dy * rect.height) / source.height, zoom: zoom)
        // Convert movement using the visible area, but constrain it using the full output.
        let bounded = candidate.window(source: source, canvas: output ?? canvas)
        return Framing(x: bounded.midX / source.width, y: bounded.midY / source.height, zoom: zoom)
    }

    package func zoomed(to zoom: Double) -> Self {
        Framing(x: x, y: y, zoom: zoom)
    }

    package func adjusted(
        drag: CGSize, magnification: Double, viewport: CGSize, source: CGSize, canvas: CanvasSize,
        through output: CanvasSize? = nil
    ) -> Self {
        guard viewport.width > 0, viewport.height > 0, magnification.isFinite, magnification > 0
        else { return self }
        return zoomed(to: zoom * magnification).moved(
            x: Double(drag.width / viewport.width), y: Double(drag.height / viewport.height),
            source: source, canvas: canvas, through: output)
    }

    /// 整张照片放在哪里，由画布裁掉其余部分。预览和导出均使用此处的计算。
    package func placement(
        source: CGSize, canvas: CanvasSize, viewport: CGSize, through output: CanvasSize? = nil
    ) -> CGRect {
        let crop = window(source: source, canvas: canvas, through: output)
        guard !crop.isEmpty else { return .zero }
        let sx = viewport.width / crop.width
        let sy = viewport.height / crop.height
        return CGRect(
            x: -crop.minX * sx, y: -crop.minY * sy, width: source.width * sx, height: source.height * sy)
    }
}
