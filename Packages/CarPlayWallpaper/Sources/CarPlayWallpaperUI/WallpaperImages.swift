#if canImport(ImageIO) && canImport(SwiftUI)
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WallpaperEditing

struct WallpaperJPEG: FileDocument, Sendable {
    static var readableContentTypes: [UTType] { [.jpeg] }
    let name: String
    let data: Data

    init(look: WallpaperLook, data: Data) {
        name = look == .day ? "Wallpaper-Day.jpg" : "Wallpaper-Night.jpg"
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
        name = configuration.file.preferredFilename ?? "Wallpaper.jpg"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let file = FileWrapper(regularFileWithContents: data)
        file.preferredFilename = name
        return file
    }
}

struct PreviewPair: Sendable {
    let day: CGImage
    let night: CGImage

    subscript(look: WallpaperLook) -> CGImage {
        look == .day ? day : night
    }
}

/// Only this worker decodes originals and rasterizes output. A pair is delivered to Files
/// only after all requested images are ready. Neither the guide nor view chrome is an input.
actor WallpaperImages {
    private enum Failure: Error { case image, sample }

    func importPhoto(_ data: Data) throws -> (jpeg: Data, preview: CGImage) {
        try Task.checkCancellation()
        let image = try Self.decode(data, limit: 4096)
        let jpeg = try Self.jpeg(image)
        guard jpeg.count <= WallpaperProject.maxPhotoBytes else { throw Failure.image }
        try Task.checkCancellation()
        return (jpeg, try Self.decode(jpeg, limit: 1600))
    }

    func previews(_ project: WallpaperProject) throws -> PreviewPair {
        let day = try Self.decode(project.artwork(.day).jpeg, limit: 1600)
        let night = project.artwork(.night).jpeg
        if night == project.artwork(.day).jpeg { return PreviewPair(day: day, night: day) }
        try Task.checkCancellation()
        return PreviewPair(day: day, night: try Self.decode(night, limit: 1600))
    }

    func export(_ project: WallpaperProject, looks: [WallpaperLook]) throws -> [WallpaperJPEG] {
        try looks.map { look in
            try Task.checkCancellation()
            return try autoreleasepool {
                let artwork = project.artwork(look)
                let image = try Self.decode(artwork.jpeg, limit: 4096)
                let size = project.size
                let output = CGSize(width: size.width, height: size.height)
                let placement = artwork.framing.placement(
                    source: CGSize(width: image.width, height: image.height), canvas: size, viewport: output)
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                    let context = CGContext(
                        data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw Failure.image }
                context.interpolationQuality = .high
                // Core Graphics has its origin at the bottom left. The editor measures from the top.
                context.draw(
                    image,
                    in: CGRect(
                        x: placement.minX, y: output.height - placement.maxY,
                        width: placement.width, height: placement.height))
                context.setFillColor(
                    red: 7 / 255, green: 22 / 255, blue: 52 / 255, alpha: project.shade(look))
                context.fill(CGRect(origin: .zero, size: output))
                guard let rendered = context.makeImage() else { throw Failure.image }
                return WallpaperJPEG(look: look, data: try Self.jpeg(rendered))
            }
        }
    }

    private static func decode(_ data: Data?, limit: Int) throws -> CGImage {
        let source: CGImageSource?
        if let data {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else {
            guard let url = Bundle.module.url(forResource: "Alpine", withExtension: "jpg") else {
                throw Failure.sample
            }
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw Failure.image }
        return image
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.image }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.image }
        return data as Data
    }
}
#endif
