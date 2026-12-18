import Foundation

/// A single binary document is the commit boundary, including both photos, framing and output size.
/// There is no asset path or Photos identifier to resolve when the editor is reopened.
package actor DraftStore {
    enum Failure: Error { case invalidProject }

    private struct Document: Codable {
        let version: Int
        let project: WallpaperProject
    }

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("wallpaper.plist") }

    package init(directory: URL) {
        self.directory = directory
    }

    package func load() throws -> WallpaperProject? {
        do {
            let length = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let length, length <= WallpaperProject.maxPhotoBytes * 2 + 64 * 1024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            let record = try PropertyListDecoder().decode(Document.self, from: Data(contentsOf: file))
            guard record.version == 1, record.project.isValid else { throw CocoaError(.fileReadCorruptFile) }
            return record.project
        } catch let error as CocoaError
            where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
        {
            return nil
        }
    }

    package func save(_ project: WallpaperProject) throws {
        guard project.isValid else { throw Failure.invalidProject }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Document(version: 1, project: project))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var location = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
        #endif
        try Task.checkCancellation()
        try data.write(to: file, options: .atomic)
    }

    package func clear() throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }
}
