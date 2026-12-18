import Foundation

/// `.cpbitmap` 像素通道顺序（仅用于已校验模板回退渲染）。
public enum CPBitmapChannelOrder: String, CaseIterable, Codable, Sendable, Hashable {
    case bgra
    case rgba

    public var displayName: String { rawValue.uppercased() }
}

/// `.cpbitmap` 解析与编码错误。
public enum CPBitmapError: Error, Equatable, Sendable, LocalizedError {
    case unrecognizedFormat(byteCount: Int)
    case invalidMetadataPlist
    case ambiguousOrInvalidStride(width: Int, height: Int, pixelByteCount: Int)
    case pixelBufferSizeMismatch(expected: Int, actual: Int)
    case unreadableFile(String)

    public var errorDescription: String? {
        switch self {
        case .unrecognizedFormat(let count):
            return "未识别的 .cpbitmap 文件尾格式（大小 \(count) 字节）"
        case .invalidMetadataPlist:
            return ".cpbitmap 尾部的 bplist00 元数据校验失败"
        case .ambiguousOrInvalidStride(let w, let h, let bytes):
            return ".cpbitmap 行对齐无法唯一确定（\(w)×\(h)，像素区 \(bytes) 字节）"
        case .pixelBufferSizeMismatch(let expected, let actual):
            return "替换像素区大小不匹配（预期 \(expected) 字节，实际 \(actual) 字节）"
        case .unreadableFile(let detail):
            return "无法读取 .cpbitmap 文件：\(detail)"
        }
    }
}

/// 几何尺寸与裁剪区域（纯值类型，不依赖 CoreGraphics 即可在 Linux 跑单测）。
public struct WallpaperPixelSize: Equatable, Hashable, Sendable, Codable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct NormalizedCropPoint: Equatable, Hashable, Sendable, Codable {
    /// 0.0...1.0，左上角为 (0, 0)。
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = min(1.0, max(0.0, x))
        self.y = min(1.0, max(0.0, y))
    }

    public static let center = NormalizedCropPoint(x: 0.5, y: 0.5)
}

public struct PixelCropRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// 已严格校验的单图 32-bit `.cpbitmap` 模板。
///
/// 格式结构（`MappedImageCache` 现代格式）：
/// `[BGRA/RGBA 32-bit 像素区（每行按 16/8/4/1 像素对齐）] + [可选 bplist00 元数据] + [28 字节固定尾]`
/// 28 字节尾（小端 UInt32，自文件末尾倒数偏移）：
/// - `-28`: reserved / flags（保留原样）
/// - `-24`: `metadataLength`
/// - `-20`: `width`
/// - `-16`: `height`
/// - `-12`: `format`（0 = noneSkip, 1 = premultiplied）
/// - `-8`:  `version`（必须为 `1`）
/// - `-4`:  `magic`（必须为 `0xDCB543A2`）
///
/// 替换像素区时原样保留该文件自身的完整 `metadata + 28 字节尾`，严禁借用另一张亮/暗文件的尾。
public struct CPBitmapTemplate: Equatable, Sendable {
    public static let magic: UInt32 = 0xDCB5_43A2
    public static let fixedTrailerLength = 28
    public static let maxDimension = 16_384
    public static let maxFileBytes = 256 * 1024 * 1024
    public static let maxPixelBytes = 128 * 1024 * 1024

    public let width: Int
    public let height: Int
    public let alignedWidth: Int
    public let format: UInt32
    public let metadataLength: Int
    public let trailerLength: Int
    public let originalData: Data

    public var pixelRegionLength: Int { alignedWidth * height * 4 }
    public var bytesPerRow: Int { alignedWidth * 4 }
    public var size: WallpaperPixelSize { WallpaperPixelSize(width: width, height: height) }

    /// 快速校验 `.cpbitmap` 28 字节定长尾签名。
    public static func hasCPBitmapSignature(_ data: Data) -> Bool {
        guard data.count >= fixedTrailerLength, data.count <= maxFileBytes else { return false }
        let magicWord = readUInt32LE(from: data, distanceFromEnd: 4)
        let version = readUInt32LE(from: data, distanceFromEnd: 8)
        let width = readUInt32LE(from: data, distanceFromEnd: 20)
        let height = readUInt32LE(from: data, distanceFromEnd: 16)
        return magicWord == magic
            && version == 1
            && width > 0 && width <= UInt32(maxDimension)
            && height > 0 && height <= UInt32(maxDimension)
    }

    /// 完整校验并解析 `.cpbitmap` 模板。
    public static func parse(_ data: Data) throws -> CPBitmapTemplate {
        guard hasCPBitmapSignature(data) else {
            throw CPBitmapError.unrecognizedFormat(byteCount: data.count)
        }
        let width = Int(readUInt32LE(from: data, distanceFromEnd: 20))
        let height = Int(readUInt32LE(from: data, distanceFromEnd: 16))
        let format = readUInt32LE(from: data, distanceFromEnd: 12)
        let metadataLength = Int(readUInt32LE(from: data, distanceFromEnd: 24))

        guard format <= 1, metadataLength <= data.count - fixedTrailerLength else {
            throw CPBitmapError.unrecognizedFormat(byteCount: data.count)
        }
        let trailerLength = fixedTrailerLength + metadataLength
        let pixelLength = data.count - trailerLength
        guard pixelLength > 0, pixelLength <= maxPixelBytes else {
            throw CPBitmapError.unrecognizedFormat(byteCount: data.count)
        }

        if metadataLength > 0 {
            let metadata = data.subdata(in: pixelLength..<(data.count - fixedTrailerLength))
            guard metadata.starts(with: Data("bplist00".utf8)),
                (try? PropertyListSerialization.propertyList(
                    from: metadata, options: [], format: nil)) != nil
            else {
                throw CPBitmapError.invalidMetadataPlist
            }
        }

        let candidateStrides = Set(
            [16, 8, 4, 1].map { alignment in
                ((width + alignment - 1) / alignment) * alignment
            }
        ).filter { aligned in
            aligned * height * 4 == pixelLength
        }
        guard candidateStrides.count == 1, let alignedWidth = candidateStrides.first else {
            throw CPBitmapError.ambiguousOrInvalidStride(
                width: width, height: height, pixelByteCount: pixelLength)
        }

        return CPBitmapTemplate(
            width: width,
            height: height,
            alignedWidth: alignedWidth,
            format: format,
            metadataLength: metadataLength,
            trailerLength: trailerLength,
            originalData: data
        )
    }

    /// 仅从字节尾读出真实像素宽高。
    public static func pixelSize(from data: Data) -> WallpaperPixelSize? {
        guard hasCPBitmapSignature(data) else { return nil }
        let width = Int(readUInt32LE(from: data, distanceFromEnd: 20))
        let height = Int(readUInt32LE(from: data, distanceFromEnd: 16))
        return WallpaperPixelSize(width: width, height: height)
    }

    /// 仅读取磁盘文件最后 28 字节取得真实像素宽高（拒绝符号链接，不把整张 16MB+ 图读入内存）。
    public static func pixelSize(at url: URL, expectedByteCount: Int? = nil) -> WallpaperPixelSize? {
        do {
            let values = try url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true,
                values.isSymbolicLink != true,
                let fileSize = values.fileSize,
                fileSize >= fixedTrailerLength,
                fileSize <= maxFileBytes,
                expectedByteCount == nil || expectedByteCount == fileSize
            else {
                return nil
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(fileSize - fixedTrailerLength))
            guard let trailer = try handle.read(upToCount: fixedTrailerLength),
                trailer.count == fixedTrailerLength
            else {
                return nil
            }
            return pixelSize(from: trailer)
        } catch {
            return nil
        }
    }

    /// 计算 Aspect-Fill 裁剪绘制区域（支持缩放倍数 `zoom >= 1.0` 与归一化中心点）。
    public static func aspectFillRect(
        imageSize: WallpaperPixelSize,
        targetSize: WallpaperPixelSize,
        center: NormalizedCropPoint = .center,
        zoom: Double = 1.0
    ) -> PixelCropRect {
        let srcW = max(1.0, Double(imageSize.width))
        let srcH = max(1.0, Double(imageSize.height))
        let dstW = max(1.0, Double(targetSize.width))
        let dstH = max(1.0, Double(targetSize.height))
        let clampedZoom = max(1.0, min(5.0, zoom))

        let baseScale = max(dstW / srcW, dstH / srcH) * clampedZoom
        let drawnW = srcW * baseScale
        let drawnH = srcH * baseScale
        let x = min(0.0, max(dstW - drawnW, dstW / 2.0 - center.x * drawnW))
        let y = min(0.0, max(dstH - drawnH, dstH / 2.0 - (1.0 - center.y) * drawnH))
        return PixelCropRect(x: x, y: y, width: drawnW, height: drawnH)
    }

    /// 用已渲染的像素区替换原像素区，并原样保留原文件的 `metadata + 28 字节尾`。
    public func replacingPixels(with rawPixels: Data) throws -> Data {
        guard rawPixels.count == pixelRegionLength else {
            throw CPBitmapError.pixelBufferSizeMismatch(
                expected: pixelRegionLength, actual: rawPixels.count)
        }
        var output = Data(capacity: pixelRegionLength + trailerLength)
        output.append(rawPixels)
        output.append(originalData.suffix(trailerLength))
        return output
    }

    /// 构造合法的 `.cpbitmap` 样本数据（用于跨平台单测与仿真夹具）。
    public static func makeValidCPBitmap(
        width: Int,
        height: Int,
        alignment: Int = 16,
        format: UInt32 = 1,
        metadata: [String: Any]? = nil,
        fillByte: UInt8 = 0x7F
    ) throws -> Data {
        guard width > 0, width <= maxDimension, height > 0, height <= maxDimension, format <= 1 else {
            throw CPBitmapError.unrecognizedFormat(byteCount: 0)
        }
        let alignedWidth = ((width + alignment - 1) / alignment) * alignment
        let totalPixelBytes = alignedWidth * height * 4
        guard totalPixelBytes > 0, totalPixelBytes <= maxPixelBytes else {
            throw CPBitmapError.unrecognizedFormat(byteCount: totalPixelBytes)
        }
        let pixelBytes = Data(repeating: fillByte, count: totalPixelBytes)
        let metadataBytes: Data
        if let metadata {
            metadataBytes = try PropertyListSerialization.data(
                fromPropertyList: metadata, format: .binary, options: 0)
        } else {
            metadataBytes = Data()
        }

        var output = Data(capacity: pixelBytes.count + metadataBytes.count + fixedTrailerLength)
        output.append(pixelBytes)
        output.append(metadataBytes)
        appendUInt32LE(0, to: &output)  // -28 reserved
        appendUInt32LE(UInt32(metadataBytes.count), to: &output)  // -24 metadataLength
        appendUInt32LE(UInt32(width), to: &output)  // -20 width
        appendUInt32LE(UInt32(height), to: &output)  // -16 height
        appendUInt32LE(format, to: &output)  // -12 format
        appendUInt32LE(1, to: &output)  // -8 version
        appendUInt32LE(magic, to: &output)  // -4 magic
        return output
    }

    private static func readUInt32LE(from data: Data, distanceFromEnd: Int) -> UInt32 {
        let start = data.count - distanceFromEnd
        let b0 = UInt32(data[data.index(data.startIndex, offsetBy: start)])
        let b1 = UInt32(data[data.index(data.startIndex, offsetBy: start + 1)]) << 8
        let b2 = UInt32(data[data.index(data.startIndex, offsetBy: start + 2)]) << 16
        let b3 = UInt32(data[data.index(data.startIndex, offsetBy: start + 3)]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}
