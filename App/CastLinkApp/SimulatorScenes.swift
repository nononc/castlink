#if DEBUG && targetEnvironment(simulator) && canImport(UIKit)
// [裁:CarPlay壁纸 开始]
#if CASTLINK_EXPERIMENTAL_WALLPAPER
import CarPlayWallpaperUI
#endif
// [裁:CarPlay壁纸 结束]
import CastLinkAppCore
import CastLinkAppDemo
import CastLinkAppUI
import CastLinkPresentation
import SwiftUI
import UIKit

/// Xcode 单场景预览与 simctl 批量截图共用同一套真实视图。正常启动和真机都不进这里。
@MainActor
struct SimulatorScenes: View {
    static var requested: [String]? {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-CastLinkDemo"), let index = args.firstIndex(of: "-CastLinkScene") else {
            return nil
        }
        return args.dropFirst(index + 1).first?.split(separator: " ").map(String.init) ?? []
    }

    let names: [String]
    let wallpaper: (CastViewModel) -> (@MainActor () -> AnyView)?

    private struct Frame {
        let sample: DemoScreen
        let model: CastViewModel
        let history: CastHistoryDetail?
        let index: Int
    }
    @State private var frame: Frame?
    @State private var failed = false
    @State private var displayedWallpaper: Int?

    var body: some View {
        ZStack {
            if failed {
                Text(verbatim: "CastLink: invalid or unavailable demo scene")
            } else if let frame {
                CastLinkRootView(model: frame.model, wallpaperDestination: wallpaper(frame.model))
                    .frozenForPreview(history: frame.history)
                    // [裁:CarPlay壁纸 开始]
                    #if CASTLINK_EXPERIMENTAL_WALLPAPER
                .environment(
                    \.wallpaperDemoScene,
                    WallpaperDemoScene(named: frame.sample.page.rawValue) { [index = frame.index] in
                        guard self.frame?.index == index else { return }
                        displayedWallpaper = index
                    })
                    #endif
                    // [裁:CarPlay壁纸 结束]
                    .environment(\.locale, Locale(identifier: frame.sample.english ? "en" : "zh-Hans"))
                    .dynamicTypeSize(frame.sample.large ? .accessibility1 : .large)
                    .preferredColorScheme(frame.sample.dark ? .dark : .light)
                    .id(frame.index)
            } else {
                ProgressView()
            }
        }
        .task { await present() }
    }

    /// 批量模式只在本次模拟器 App 自己的临时目录内交换序号。截图由宿主 simctl 完成。
    private var batch: URL? {
        guard let ticket = ProcessInfo.processInfo.environment["CASTLINK_UI_BATCH"],
            ticket.hasPrefix("CastLinkUI."), !ticket.contains("/")
        else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent(ticket, isDirectory: true)
    }

    private func present() async {
        let folder = batch
        do {
            guard !names.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            for (index, name) in names.enumerated() {
                guard let scene = DemoScreen(name) else { throw CocoaError(.fileReadCorruptFile) }
                let (world, state) = try await scene.freeze()
                let copy: CastCopy = scene.english ? .english : .chineseSimplified
                let model = CastViewModel(
                    controller: world.controller, initial: state, copy: copy,
                    browserReceiverPort: DemoWorld.browserReceiverPort,
                    manualProtocols: DemoWorld.manualProtocols,
                    carWiFi: InMemoryCarWiFiStore(), hasWiFiOverride: true, asksCarForHotspot: true)
                var history: CastHistoryDetail?
                switch scene.page {
                case .settings: model.tab = .settings
                case .experiments:
                    model.tab = .settings
                    model.settingsPath = [.experiments]
                case .wallpaper, .single, .pair, .manage, .pending, .studio:
                    guard wallpaper(model) != nil else { throw CocoaError(.featureUnsupported) }
                    model.tab = .settings
                    model.settingsPath = [.wallpaper]
                case .detail: model.castPath = [.details]
                case .history:
                    history = Self.history(copy)
                    guard history != nil else { throw CocoaError(.fileReadCorruptFile) }
                case .add: model.showsAddCar = true
                case .scan, .browser, .joining, .cars: break
                }
                frame = Frame(sample: scene, model: model, history: history, index: index)
                guard let folder else { return }
                // 低速模拟器上导航和图片解码可能慢于计时器。只接受本帧目标视图的就绪信号。
                let needsWallpaper = model.settingsPath.contains(.wallpaper)
                let readyDeadline = ContinuousClock.now + .seconds(75)
                while UIApplication.shared.applicationState != .active
                    || (needsWallpaper && displayedWallpaper != index)
                {
                    guard ContinuousClock.now < readyDeadline else { throw CocoaError(.fileReadUnknown) }
                    try await Task.sleep(for: .milliseconds(150))
                }
                // 等导航和弹表单的转场动画结束；宿主未截图前不轮播。
                try await Task.sleep(for: .milliseconds(1400))
                try name.write(
                    to: folder.appendingPathComponent("\(index).ready"), atomically: true, encoding: .utf8)
                let ack = folder.appendingPathComponent("\(index).next")
                let deadline = ContinuousClock.now + .seconds(90)
                while !FileManager.default.fileExists(atPath: ack.path) {
                    guard ContinuousClock.now < deadline else { return }
                    try await Task.sleep(for: .milliseconds(150))
                }
                // Unmount the presenter before installing the next navigation stack on iOS 16.
                if index + 1 < names.count, scene.page == .studio || scene.page == .add {
                    frame = nil
                    try await Task.sleep(for: .milliseconds(600))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            failed = true
            if let folder { try? Data().write(to: folder.appendingPathComponent("failed")) }
        }
    }

    /// 与 CastHistoryTests 使用同一类仿真事件，让实际记录解析器生成标题、失败原因和长代号。
    private static func history(_ copy: CastCopy) -> CastHistoryDetail? {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func note(_ topic: String, _ seconds: Double, _ fields: [String: String] = [:]) -> DiagnosticsRecord {
            var record = DiagnosticsRecord(time: start + seconds, process: .app, kind: .note)
            record.note = .init(topic: topic, fields: fields.map { .init(name: $0.key, value: $0.value) })
            return record
        }
        let records = [
            note("cast.start", 0, ["n": "1", "source": "carplay.same-device", "sink": "browser.receiver"]),
            note("carplay.iap2.session_requested", 1.7),
            note("carplay.iap2.control_connect_timeout", 46.7, ["requested": "1", "linked": "1"]),
            note(
                "cast.end", 46.9,
                [
                    "n": "1", "cause": "failed", "stage": "media", "reason": "contentDidNotStart",
                    "frames": "0",
                ]),
        ]
        return CastPresentation(copy: copy).castHistory(records, now: start + 60).first?.detail
    }
}
#endif
