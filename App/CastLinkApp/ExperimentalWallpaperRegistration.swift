// [裁:CarPlay壁纸 开始]
#if CASTLINK_EXPERIMENTAL_WALLPAPER
import CarPlayWallpaperCore
import CarPlayWallpaperUI
import CastLinkAppCore
import CastLinkAppUI
import CastLinkPorts
import CastLinkPresentation
import Foundation
import SwiftUI

/// 独立壁纸子包在 App 组合根里的唯一装配入口（默认同时注册 `worse_query` 与 `hotd0g` 跨容器访问提供者）。
/// 正常模式与 `-CastLinkDemo` 演示模式按需惰性初始化，存储目录、草稿与 `UserDefaults` 完全隔离。
@MainActor
enum ExperimentalWallpaperRegistration {
    private static var cachedLiveRegistry: WallpaperProviderRegistry?
    private static var cachedDemoRegistry: WallpaperProviderRegistry?

    private static func registry(isDemo: Bool) -> WallpaperProviderRegistry {
        if isDemo {
            if let existing = cachedDemoRegistry { return existing }
            let created = WallpaperRuntimeBootstrap.makeDemoFixtureRegistry()
            cachedDemoRegistry = created
            return created
        } else {
            if let existing = cachedLiveRegistry { return existing }
            let created = WallpaperRuntimeBootstrap.makeDefaultRegistry()
            cachedLiveRegistry = created
            return created
        }
    }

    static func makeDestination(model: CastViewModel, notes: (any DiagnosticNotes)?)
        -> @MainActor () -> AnyView
    {
        {
            #if DEBUG
            let isDemo = ProcessInfo.processInfo.arguments.contains("-CastLinkDemo")
            #else
            let isDemo = false
            #endif
            let isChinese = model.copy.language == .chineseSimplified
            let hooks = WallpaperHostHooks(
                isHostBusy: { model.snapshot.session != nil },
                hostBusyMessage: isChinese
                    ? "正在投屏中，请先停止投屏后再写入或恢复系统壁纸。"
                    : "Casting is active. Stop casting before writing or restoring system wallpapers.",
                onDiagnostic: { event in
                    guard let notes else { return }
                    var items: [DiagnosticNote.Field] = [
                        .init("level", event.level.rawValue),
                        .init("msg", event.message),
                    ]
                    for key in event.fields.keys.sorted() {
                        if let val = event.fields[key] {
                            items.append(.init(key, val))
                        }
                    }
                    notes.record(
                        DiagnosticNote(topic: "wallpaper.\(event.stage.rawValue)", fields: items))
                }
            )
            let registry = Self.registry(isDemo: isDemo)
            return AnyView(
                LiveWallpaper(model: model) { size in
                    CarPlayWallpaperView(
                        registry: registry,
                        hooks: hooks,
                        suggestedSize: size,
                        language: isChinese ? .chinese : .english,
                        isDemoMode: isDemo,
                        onEvent: { event in
                            notes?.note("wallpaper.studio", ["event": event.rawValue])
                        })
                })
        }
    }

    /// Keep the current destination alive when another vehicle connects or its video format changes.
    @MainActor
    private struct LiveWallpaper: View {
        @ObservedObject var model: CastViewModel
        let content: @MainActor ((width: Int, height: Int)?) -> CarPlayWallpaperView

        var body: some View {
            content(ExperimentalWallpaperRegistration.suggestedSize(model.snapshot))
        }
    }

    private static func suggestedSize(_ snapshot: CastSnapshot) -> (width: Int, height: Int)? {
        guard let last = snapshot.lastReceiver else { return nil }
        let key = ReceiverInterfaceSize.key(sinkID: last.sinkID, identity: last.identity)
        guard let size = snapshot.interfaceSizes[key], let width = size.pixelWidth,
            let height = size.pixelHeight
        else { return nil }
        return (width, height)
    }
}
#endif
// [裁:CarPlay壁纸 结束]
