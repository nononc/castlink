#if canImport(SwiftUI)
import CoreTransferable
import CastLinkPresentation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 导出诊断记录：用户点了分享才把各存储里的记录合成一个文件（写进临时目录下自己的子目录交给系统分享；
/// 留到什么时候见 `DiagnosticsExports`）。
/// 两种：全部记录（设置 › 诊断信息）；只带一遍投屏的（那一遍的记录页）。文件格式一样。
public struct DiagnosticsFile: Transferable, Sendable {
    /// 只导出一遍时认是哪一遍用的：它开始的时刻，和把记录切成一遍一遍的展示层。
    struct OneCast: Sendable {
        let started: Date
        let presentation: CastPresentation
    }

    /// 只导出一遍、而那一遍的记录已经不在了（记录文件写满挪掉了、被清空了）：没有文件可给。
    public struct CastRecordsGone: Error, Equatable {}

    let stores: [any DiagnosticsStore]
    let info: DiagnosticsInfo
    /// nil 是导出全部。
    var cast: OneCast?
    /// 系统来要文件的那一刻才发现那一遍的记录已经不在了：叫一声（在系统合成文件的那条线上叫，别在里面等）。
    var onCastGone: (@Sendable () -> Void)?

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            SentTransferredFile(try file.written(at: Date(), in: FileManager.default.temporaryDirectory))
        }
    }

    /// 合成这一刻的文件写到盘上，返回写在哪：临时目录下自己的那个子目录；以前导出的先删掉，只留写下不到一分钟的
    /// （见 `DiagnosticsExports`）。那一遍的记录已经不在了的：什么都不写，叫一声 `onCastGone`，把错抛出去。
    func written(at now: Date, in temporary: URL) throws -> URL {
        let (bundle, name): (DiagnosticsBundle, String)
        do {
            (bundle, name) = try self.bundle(at: now)
        } catch {
            onCastGone?()
            throw error
        }
        let url = try DiagnosticsExports.location(for: name, in: temporary, now: now)
        try bundle.encoded().write(to: url, options: .atomic)
        return url
    }

    /// 要导出的那一遍此刻还在不在记录里。导出全部的那一种总是在。要把各存储读一遍（记录文件可能有上百 KB）：
    /// 界面上用下面那个不占主线程的。
    var castIsRecorded: Bool {
        guard let cast else { return true }
        return !cast.presentation.castExport(stores.flatMap { $0.records() }, startedAt: cast.started).isEmpty
    }

    /// 同 `castIsRecorded`，给界面用：这个函数不归哪个 actor，从主线程上叫它也是换到后台去读。
    func castIsStillRecorded() async -> Bool { castIsRecorded }

    /// 这一刻导出来的内容和文件名。只导出一遍、而那一遍的记录已经不在了的：抛 `CastRecordsGone`。**不拿全部记录
    /// 顶替**（早先是这样，为的是不给人一个空文件）：用户点的是「导出本次记录」，全部记录里是别的投屏；要全部
    /// 由他自己另点「导出全部诊断信息」。
    func bundle(at now: Date) throws -> (DiagnosticsBundle, String) {
        guard let cast else {
            return (
                DiagnosticsBundle(exportedAt: now, info: info, stores: stores),
                DiagnosticsBundle.fileName(at: now)
            )
        }
        guard
            let file = cast.presentation.castExportFile(
                stores.flatMap { $0.records() }, startedAt: cast.started, info: info, at: now)
        else { throw CastRecordsGone() }
        return (file.bundle, file.name)
    }
}

extension CastViewModel {
    /// 要导出的诊断记录；没有诊断记录（预览）时为 nil，界面就不画导出的按钮。
    public var diagnosticsFile: DiagnosticsFile? {
        diagnostics.map { DiagnosticsFile(stores: $0.stores, info: $0.info) }
    }

    /// 只带 `started` 那一刻开始的那一遍投屏的导出文件。
    public func diagnosticsFile(forCastStartedAt started: Date) -> DiagnosticsFile? {
        diagnostics.map {
            DiagnosticsFile(
                stores: $0.stores, info: $0.info, cast: .init(started: started, presentation: presentation))
        }
    }

    /// 这一刻能不能清空诊断记录：有诊断记录，而且没在投屏（投着清的话这一遍开头的记录没了，剩半截读不了）。
    public var canClearDiagnostics: Bool { diagnostics != nil && snapshot.session == nil }

    /// 用户确认了「清空诊断信息」：各存储删空、导出过的文件删掉，随即补一条启动记录和一笔 `diagnostics.cleared`，再把此刻的快照记
    /// 一遍（车机清单、本机地址、设置、内容源）。设置、Wi‑Fi、证书、车机清单都不在这些存储里，不受影响。
    ///
    /// - Returns: false：没清（没有诊断记录、正投着），或者有文件没删掉——那一笔记的是
    ///   `diagnostics.clear_incomplete`，不说「清空了」。
    @discardableResult
    public func clearDiagnostics() -> Bool {
        guard let diagnostics, canClearDiagnostics else { return false }
        // 各存储删空；导出过的那几份也删掉——用户点「清空」时以为手机上的诊断都没了。
        var left: DiagnosticsLeft?
        do {
            try DiagnosticsClearing.clear(
                stores: diagnostics.stores, exportsIn: FileManager.default.temporaryDirectory)
        } catch {
            left = error as? DiagnosticsLeft ?? DiagnosticsLeft(stores: 0, exports: 0, exportsListed: false)
        }
        diagnostics.recorder.cleared(diagnostics.info, left: left)
        diagnostics.recorder.record(snapshot)
        return left == nil
    }
}

/// 「导出全部诊断信息」「导出本次记录」：系统分享。
struct ExportDiagnosticsLink: View {
    let file: DiagnosticsFile
    let title: String
    let copy: CastCopy

    var body: some View {
        ShareLink(item: file, preview: SharePreview(copy.diagnosticsFileTitle)) {
            Label(title, systemImage: "square.and.arrow.up")
        }
    }
}

/// 「导出本次记录」那一行。那一遍的记录已经不在了的：换成一句说明，下面跟「导出全部诊断信息」——不替用户
/// 导出别的东西，要全部由他自己点。
///
/// 两处看得出「不在了」：这一行出现时先在后台看一眼；点了分享、系统来要文件的那一刻再看一次（页面开着的工夫
/// 里记录才被新的覆盖的）。
struct ExportThisCastRows: View {
    let file: DiagnosticsFile
    /// 导出全部的那一份；没有就只写那一句。
    let everything: DiagnosticsFile?
    let copy: CastCopy
    @StateObject private var records = CastRecordsWatch()

    var body: some View {
        if records.gone {
            Text(copy.thisCastRecordsGone).font(.subheadline).foregroundStyle(.secondary)
            if let everything {
                ExportDiagnosticsLink(file: everything, title: copy.exportAllDiagnostics, copy: copy)
            }
        } else {
            ExportDiagnosticsLink(file: records.watching(file), title: copy.exportThisCast, copy: copy)
                .task { await records.look(at: file) }
        }
    }
}

/// 一遍投屏的记录还在不在：`ExportThisCastRows` 的那一格状态。
@MainActor
final class CastRecordsWatch: ObservableObject {
    @Published private(set) var gone = false

    /// 这一行出现时看一眼（读各存储的那一下不在主线程上）。
    func look(at file: DiagnosticsFile) async {
        if await !file.castIsStillRecorded() { gone = true }
    }

    /// 同一份文件，系统来要它、发现那一遍的记录不在了时回到这里说一声。
    func watching(_ file: DiagnosticsFile) -> DiagnosticsFile {
        var file = file
        file.onCastGone = { [weak self] in
            // 另起的任务（照 Tools/ci/tasks-baseline.txt 开头那三条看过）：① 它只把「不在了」这一格立起来，没有
            // 可取消的事；② 句柄不留：一句话就办完；③ 叫几回都是立同一格，这一行没了（self 已释放）就不做。
            Task { @MainActor in self?.gone = true }
        }
        return file
    }
}
#endif
