// 本文件中的系统 `UIImage` CPBitmap 优先读写与原始模板回退编解码思路参考自：
// - LinkPass888/CarCanvas（https://github.com/LinkPass888/CarCanvas，提交 1378038，GPL-3.0）的 `WallpaperService.swift` / `CPBitmapTemplate.swift`。
// 完整开源声明见仓库根目录 `THIRD_PARTY_NOTICES.md`。

import CarPlayWallpaperCore
import Foundation
import WallpaperEditing

#if canImport(Darwin)
import WallpaperSandboxBridge
#endif

#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// `.cpbitmap` 缩略图解码与裁剪重编码工具：
/// - 预览解码优先走系统 `+[UIImage imageWithContentsOfCPBitmapFile:flags:0]`（兼容压缩与分块变体），失败再回退 `CPBitmapTemplate`；
/// - 替换编码先按 `Framing`（拖拽平移 + 缩放）与夜间暗度栅格化至目标真实像素尺寸，
///   优先走系统 `-[UIImage writeToCPBitmapFile:flags:1]` 并核验 28B 签名与像素宽高，不可用时回退原文件自身 `CPBitmapTemplate` 像素替换。
public enum WallpaperImageCodec: Sendable {
    public static let maxThumbnailDimension = 360

    #if canImport(CoreGraphics) && canImport(ImageIO)
    /// 从用户输入图片数据解码正向 `CGImage`（应用 EXIF 方向，限制最长边 4096 像素）。
    public static func decodeInputPhoto(_ data: Data, maxDimension: Int = 4096) throws -> CGImage {
        guard !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil)
        else {
            throw CPBitmapError.unreadableFile("无法识别所选照片格式")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CPBitmapError.unreadableFile("解码照片像素失败")
        }
        return image
    }

    /// 读取捆绑的默认山湖示例图供快速预览与套用。
    public static func loadBundledSamplePhoto(maxDimension: Int = 2400) throws -> CGImage {
        guard let url = Bundle.module.url(forResource: "Alpine", withExtension: "jpg"),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else {
            throw CPBitmapError.unreadableFile("未找到内置示例壁纸资源")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CPBitmapError.unreadableFile("解码示例壁纸失败")
        }
        return image
    }

    /// 从 `.cpbitmap` 字节生成小尺寸缩略图（优先系统解码器，回退已校验的 32-bit 模板解码）。
    public static func decodePreviewThumbnail(
        from cpbitmapData: Data,
        order: CPBitmapChannelOrder = .bgra,
        maxDimension: Int = maxThumbnailDimension
    ) -> CGImage? {
        #if canImport(Darwin)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clk-preview-\(UUID().uuidString).cpbitmap")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        if (try? cpbitmapData.write(to: tempURL, options: .atomic)) != nil {
            var errText: NSString?
            if let nativeCG = CLKWallpaperCopyNativeCPBitmapImage(tempURL, &errText) {
                return makeThumbnail(from: nativeCG, maxDimension: maxDimension) ?? nativeCG
            }
        }
        #endif

        guard let template = try? CPBitmapTemplate.parse(cpbitmapData),
            let decoded = decodeRawTemplate(template, order: order)
        else {
            return nil
        }
        return makeThumbnail(from: decoded, maxDimension: maxDimension) ?? decoded
    }

    /// 获取目标 `.cpbitmap` 的真实像素尺寸（优先读 28B 文件尾，回退系统解码器）。
    public static func resolveTargetPixelSize(from originalData: Data) -> WallpaperPixelSize? {
        if let size = CPBitmapTemplate.pixelSize(from: originalData) {
            return size
        }
        #if canImport(Darwin)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clk-size-\(UUID().uuidString).cpbitmap")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        if (try? originalData.write(to: tempURL, options: .atomic)) != nil,
            let nativeCG = CLKWallpaperCopyNativeCPBitmapImage(tempURL, nil)
        {
            return WallpaperPixelSize(width: nativeCG.width, height: nativeCG.height)
        }
        #endif
        return nil
    }

    /// 将源 `CGImage` 按目标真实尺寸、交互裁剪参数（`x`/`y`/`zoom`）与可选暗度编码为合法 `.cpbitmap`。
    /// 每一份输出严格对齐该目标文件自身的像素尺寸或文件尾，绝不跨浅色/深色混用文件尾。
    public static func encodeReplacement(
        sourceImage: CGImage,
        originalCPBitmapData: Data,
        centerX: Double = 0.5,
        centerY: Double = 0.5,
        zoom: Double = 1.0,
        dimming: Double = 0.0,
        order: CPBitmapChannelOrder = .bgra
    ) throws -> (cpbitmapData: Data, thumbnail: CGImage?) {
        guard let targetSize = resolveTargetPixelSize(from: originalCPBitmapData),
            targetSize.width > 0, targetSize.height > 0,
            targetSize.width <= CPBitmapTemplate.maxDimension,
            targetSize.height <= CPBitmapTemplate.maxDimension
        else {
            throw CPBitmapError.unrecognizedFormat(byteCount: originalCPBitmapData.count)
        }

        let rasterized = try rasterizeCroppedImage(
            sourceImage: sourceImage,
            targetSize: targetSize,
            centerX: centerX,
            centerY: centerY,
            zoom: zoom,
            dimming: dimming
        )
        let thumb = makeThumbnail(from: rasterized, maxDimension: maxThumbnailDimension)

        #if canImport(Darwin)
        if CLKWallpaperNativeCPBitmapWriterAvailable() {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("clk-encode-\(UUID().uuidString).cpbitmap")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            var errText: NSString?
            if CLKWallpaperWriteNativeCPBitmap(rasterized, tempURL, &errText),
                let written = try? Data(contentsOf: tempURL),
                CPBitmapTemplate.hasCPBitmapSignature(written),
                CPBitmapTemplate.pixelSize(from: written) == targetSize
            {
                return (written, thumb)
            }
        }
        #endif

        let template = try CPBitmapTemplate.parse(originalCPBitmapData)
        let encoded = try renderIntoTemplate(rasterizedImage: rasterized, template: template, order: order)
        return (encoded, thumb)
    }

    // MARK: - 内部渲染辅助

    private static func rasterizeCroppedImage(
        sourceImage: CGImage,
        targetSize: WallpaperPixelSize,
        centerX: Double,
        centerY: Double,
        zoom: Double,
        dimming: Double
    ) throws -> CGImage {
        let width = targetSize.width
        let height = targetSize.height
        guard
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? Optional(CGColorSpaceCreateDeviceRGB()),
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
            )
        else {
            throw CPBitmapError.unreadableFile("无法创建目标尺寸图像渲染上下文")
        }

        context.interpolationQuality = .high
        let drawRect: CGRect
        if let canvas = CanvasSize.slotCanvas(width: width, height: height) {
            let framing = Framing(x: centerX, y: centerY, zoom: zoom)
            let placement = framing.placement(
                source: CGSize(width: sourceImage.width, height: sourceImage.height),
                canvas: canvas,
                viewport: CGSize(width: width, height: height)
            )
            // CoreGraphics 原点在左下角，而编辑器视口原点在左上角
            drawRect = CGRect(
                x: placement.minX,
                y: CGFloat(height) - placement.maxY,
                width: placement.width,
                height: placement.height
            )
        } else {
            let rect = CPBitmapTemplate.aspectFillRect(
                imageSize: WallpaperPixelSize(width: sourceImage.width, height: sourceImage.height),
                targetSize: targetSize,
                center: NormalizedCropPoint(x: centerX, y: centerY),
                zoom: zoom
            )
            drawRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        }

        context.draw(sourceImage, in: drawRect)

        let clampedDim = min(0.75, max(0.0, dimming))
        if clampedDim > 0.001 {
            context.setFillColor(
                red: 7.0 / 255.0,
                green: 22.0 / 255.0,
                blue: 52.0 / 255.0,
                alpha: clampedDim
            )
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        guard let out = context.makeImage() else {
            throw CPBitmapError.unreadableFile("无法生成裁剪后的壁纸位图")
        }
        return out
    }

    private static func renderIntoTemplate(
        rasterizedImage: CGImage,
        template: CPBitmapTemplate,
        order: CPBitmapChannelOrder
    ) throws -> Data {
        var pixels = Data(count: template.pixelRegionLength)
        let ok = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                let context = CGContext(
                    data: base,
                    width: template.width,
                    height: template.height,
                    bitsPerComponent: 8,
                    bytesPerRow: template.bytesPerRow,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: bitmapInfo(format: template.format, order: order).rawValue
                )
            else {
                return false
            }
            context.interpolationQuality = .high
            context.draw(
                rasterizedImage,
                in: CGRect(x: 0, y: 0, width: template.width, height: template.height)
            )
            return true
        }
        guard ok else {
            throw CPBitmapError.unreadableFile("写入 .cpbitmap 像素缓冲区失败")
        }
        return try template.replacingPixels(with: pixels)
    }

    private static func decodeRawTemplate(
        _ template: CPBitmapTemplate,
        order: CPBitmapChannelOrder
    ) -> CGImage? {
        let pixelSlice = Data(template.originalData.prefix(template.pixelRegionLength))
        guard let provider = CGDataProvider(data: pixelSlice as CFData) else { return nil }
        return CGImage(
            width: template.width,
            height: template.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: template.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo(format: template.format, order: order),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func makeThumbnail(from image: CGImage, maxDimension: Int) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let scale = min(1.0, Double(maxDimension) / Double(max(image.width, image.height)))
        if scale >= 0.999 { return image }
        let outW = max(1, Int((Double(image.width) * scale).rounded()))
        let outH = max(1, Int((Double(image.height) * scale).rounded()))
        guard
            let context = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
            )
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return context.makeImage()
    }

    private static func bitmapInfo(format: UInt32, order: CPBitmapChannelOrder) -> CGBitmapInfo {
        let alpha: CGImageAlphaInfo
        if format == 0 {
            alpha = (order == .bgra) ? .noneSkipFirst : .noneSkipLast
        } else {
            alpha = (order == .bgra) ? .premultipliedFirst : .premultipliedLast
        }
        let byteOrder: CGBitmapInfo = (order == .bgra) ? .byteOrder32Little : .byteOrder32Big
        return CGBitmapInfo(rawValue: alpha.rawValue).union(byteOrder)
    }
    #endif
}
