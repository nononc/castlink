#if canImport(SwiftUI) && canImport(ImageIO)
import Foundation
import SwiftUI
import WallpaperEditing

/// 只拥有这一页的编辑会话。文件、图像和投屏不共享可变状态。
@MainActor
final class WallpaperViewModel: ObservableObject {
    let copy: StudioCopy
    @Published var recentDisplay: CanvasSize?
    var suggestedSize: CanvasSize? { Self.exportSize(for: recentDisplay) }
    private let store: DraftStore
    private let images = WallpaperImages()
    private let onEvent: @Sendable (WallpaperEvent) -> Void

    @Published private(set) var project: WallpaperProject
    @Published private(set) var previews: PreviewPair?
    @Published var look: WallpaperLook = .day
    @Published var showsGuide = false
    @Published var previewOverride: CanvasSize?
    @Published private(set) var jobs = EditorJobs()
    @Published private(set) var notice: String?
    @Published var failure: String?
    @Published private(set) var unreadableDraft = false
    @Published private(set) var hasDraft = false
    @Published private(set) var documents: [WallpaperJPEG] = []
    @Published var choosesDestination = false
    /// 仅由本模型安排和取消。用例可直接等待这一轮结束，无需轮询或猜测图片处理时间。
    private(set) var work: Task<Void, Never>?

    var busy: Bool { jobs.current != nil }
    var framing: Framing { project.artwork(look).framing }
    var usingSample: Bool { project.artwork(look).jpeg == nil }
    var preview: WallpaperPreview {
        let original = hasDraft || !usingSample || project.size != .standard ? project.size : nil
        return WallpaperPreview(
            recent: recentDisplay.map { ($0.width, $0.height) }, original: original, manual: previewOverride)
    }

    // A display-only ratio can be taller or wider than the JPEG encoder allows.
    private static func exportSize(for size: CanvasSize?) -> CanvasSize? {
        size.flatMap { CanvasSize(width: $0.width, height: $0.height) }
    }

    init(
        size: CanvasSize?, language: WallpaperLanguage, store: DraftStore,
        previewOverride: CanvasSize? = nil,
        onEvent: @escaping @Sendable (WallpaperEvent) -> Void
    ) {
        recentDisplay = size
        self.previewOverride = previewOverride
        project = WallpaperProject(size: Self.exportSize(for: size) ?? .standard)
        copy = StudioCopy(language: language)
        self.store = store
        self.onEvent = onEvent
    }

    func open() {
        guard previews == nil, !busy else { return }
        let initial = project
        start(.opening) { [store, images] in
            do {
                let saved = try await store.load()
                let project = saved ?? initial
                let previews = try await images.previews(project)
                return .opened(project, previews, hasDraft: saved != nil, damaged: false)
            } catch {
                try Task.checkCancellation()
                let sample = try await images.previews(initial)
                return .opened(initial, sample, hasDraft: true, damaged: true)
            }
        }
    }

    func importPhoto(_ load: @escaping @MainActor () async throws -> Data) {
        let target = look
        let previous = project
        start(.importing) { [images] in
            let raw = try await load()
            try Task.checkCancellation()
            let photo = try await images.importPhoto(raw)
            var updated = previous
            updated.replacePhoto(photo.jpeg, for: target)
            return .photo(updated, photo.preview, target)
        }
    }

    func useSample() {
        let target = look
        let previous = project
        start(.importing) { [images] in
            var updated = previous
            updated.replacePhoto(nil, for: target)
            let sample = try await images.previews(WallpaperProject())
            return .photo(updated, sample.day, target)
        }
    }

    func changeSize(_ size: CanvasSize) {
        guard !busy, size != project.size else { return }
        notice = nil
        project.size = size
    }

    func setFraming(_ framing: Framing) {
        guard !busy else { return }
        notice = nil
        project.setFraming(framing, for: look)
    }

    func setLinked(_ linked: Bool) {
        guard !busy else { return }
        notice = nil
        project.setLinked(linked)
        if linked, let previews {
            self.previews = PreviewPair(day: previews.day, night: previews.day)
        }
    }

    func setShade(_ shade: Double) {
        guard !busy else { return }
        notice = nil
        project.setNightShade(shade)
    }

    func save() {
        let snapshot = project
        start(.saving) { [store] in
            try await store.save(snapshot)
            return .saved
        }
    }

    func clear() {
        let initial = WallpaperProject(size: suggestedSize ?? .standard)
        start(.clearing) { [store, images] in
            let sample = try await images.previews(initial)
            try await store.clear()
            return .opened(initial, sample, hasDraft: false, damaged: false)
        }
    }

    func prepareExport(_ looks: [WallpaperLook]) {
        guard !looks.isEmpty else { return }
        let snapshot = project
        start(.exporting) { [images] in
            .prepared(try await images.export(snapshot, looks: looks))
        }
    }

    func completeExport(_ result: Result<[URL], any Error>) {
        choosesDestination = false
        defer { documents = [] }
        switch result {
        case .success(let urls) where !urls.isEmpty && urls.count == documents.count:
            notice = copy.exportSuccess
            onEvent(.exported)
        case .failure(let error) where (error as? CocoaError)?.code == .userCancelled:
            break
        default:
            failure = copy.exportError
            onEvent(.exportFailed)
        }
    }

    func cancel() {
        jobs.cancel()
        work?.cancel()
        work = nil
    }

    /// 视图关闭时的收尾：取消尚未完成的读图/导出任务，但绝不中途掐断已经发起的「保存草稿」写盘任务。
    func handleDisappear() {
        guard jobs.current != .saving else { return }
        cancel()
    }

    /// 点击「完成」关闭页面前调用：若「保存草稿」仍在进行中则等待其落盘完成；保存成功返回 `true`，失败保留错误提示并返回 `false`。
    func completePendingSaveBeforeDismiss() async -> Bool {
        if jobs.current == .saving, let inFlight = work {
            await inFlight.value
            return failure == nil
        }
        return true
    }

    func leaveExport() {
        if jobs.current == .exporting { cancel() }
        if !choosesDestination { documents = [] }
    }

    private enum Outcome {
        case opened(WallpaperProject, PreviewPair, hasDraft: Bool, damaged: Bool)
        case photo(WallpaperProject, CGImage, WallpaperLook)
        case saved
        case prepared([WallpaperJPEG])
    }

    /// 先在主线程登记，再启动任务。选图可以替代选图，旧结果（包括失败）不得覆盖新的一次。
    private func start(
        _ operation: EditorJobs.Operation,
        action: @escaping @MainActor () async throws -> Outcome
    ) {
        guard let ticket = jobs.begin(operation) else { return }
        work?.cancel()
        notice = nil
        failure = nil
        work = Task { [weak self] in
            let result: Result<Outcome, any Error>
            do {
                result = .success(try await action())
            } catch {
                result = .failure(error)
            }
            guard let self, self.jobs.finish(ticket) else { return }
            self.work = nil
            switch result {
            case .success(let value): self.accept(value, from: operation)
            case .failure(let error):
                if !(error is CancellationError) { self.fail(operation) }
            }
        }
    }

    private func accept(_ result: Outcome, from operation: EditorJobs.Operation) {
        switch result {
        case .opened(let project, let previews, let hasDraft, let damaged):
            self.project = project
            self.previews = previews
            self.hasDraft = hasDraft
            unreadableDraft = damaged
            if damaged { failure = copy.draftError }
            if operation == .clearing {
                look = .day
                previewOverride = nil
                notice = copy.cleared
                onEvent(.draftCleared)
            }
        case .photo(let project, let photo, let target):
            guard let old = previews else { return }
            self.project = project
            previews = PreviewPair(
                day: project.linked || target == .day ? photo : old.day,
                night: project.linked || target == .night ? photo : old.night)
        case .saved:
            unreadableDraft = false
            hasDraft = true
            notice = copy.saved
            onEvent(.draftSaved)
        case .prepared(let documents):
            self.documents = documents
            choosesDestination = true
        }
    }

    private func fail(_ operation: EditorJobs.Operation) {
        switch operation {
        case .opening, .importing:
            failure = copy.photoError
            onEvent(.importFailed)
        case .saving: failure = copy.saveError
        case .clearing: failure = copy.clearError
        case .exporting:
            failure = copy.exportError
            onEvent(.exportFailed)
        }
    }
}
#endif
