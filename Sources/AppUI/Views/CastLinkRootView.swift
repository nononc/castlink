#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkPresentation
import SwiftUI

/// App 的根视图：第一次打开先是引导，之后是投屏 / 设置两栏。组合根建好 `CastViewModel` 后把它交给这里。
@MainActor
public struct CastLinkRootView: View {
    @ObservedObject private var model: CastViewModel
    private let wallpaperDestination: (@MainActor () -> AnyView)?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    // iOS 16 上弹出的表单不总能继承外层覆盖的字号。
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showsManualEntry = false

    public init(
        model: CastViewModel,
        wallpaperDestination: (@MainActor () -> AnyView)? = nil
    ) {
        self.model = model
        self.wallpaperDestination = wallpaperDestination
        if wallpaperDestination == nil, model.settingsPath.contains(.wallpaper) {
            model.settingsPath.removeAll { $0 == .wallpaper }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private var frozen = false
    private var history: CastHistoryDetail?

    /// 沿用真正的标签、导航和表单，不订阅控制器，避免刚装好的演示快照被下一次回调替换。
    public func frozenForPreview(history: CastHistoryDetail? = nil) -> Self {
        var view = self
        view.frozen = true
        view.history = history
        return view
    }
    #endif

    public var body: some View {
        #if DEBUG && targetEnvironment(simulator)
        if let history {
            NavigationStack { CastHistoryDetailView(detail: history, copy: model.copy) }
        } else if frozen {
            tabs
        } else {
            live
        }
        #else
        live
        #endif
    }

    private var live: some View {
        ZStack {
            if let onboarding = model.onboarding {
                OnboardingView(model: model, onboarding: onboarding)
            } else {
                tabs
            }
            // 在预览上操作车载界面的那一页：开着时盖住下面整个界面
            PreviewOperationLayer(model: model)
        }
        .modifier(PreviewOperationChrome(screen: model.previewOperationScreen))
        .task {
            model.start()
            model.noteAppearance(dark: colorScheme == .dark)
            switch scenePhase {
            case .active: model.noteLaunchScene(foreground: true)
            case .background: model.noteLaunchScene(foreground: false)
            case .inactive: model.noteInactiveLaunch()
            @unknown default: break
            }
        }
        .onChange(of: colorScheme) { scheme in model.noteAppearance(dark: scheme == .dark) }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                model.sceneBecameActive()
                // 在后台时系统按日落切了深浅色，回到前台才知道
                model.noteAppearance(dark: colorScheme == .dark)
            case .background: model.sceneEnteredBackground()
            default: break
            }
        }
    }

    private var tabs: some View {
        let copy = model.copy
        return TabView(selection: $model.tab) {
            NavigationStack(path: $model.castPath) {
                HomeView(model: model, showsManualEntry: $showsManualEntry)
                    .navigationDestination(for: CastRoute.self) { route in
                        switch route {
                        case .details: CastDetailView(model: model)
                        case .receiverDetails(let id, let tapped):
                            CastDetailView(model: model, receiverID: id, tapped: tapped?.peer)
                        case .carDetails(let key): CastDetailView(model: model, carKey: key)
                        case .connectionDiagnostics(let tapped, let number):
                            LiveCastDiagnosticsView(
                                model: model, target: .init(peer: tapped.peer, number: number),
                                initialEntry: nil)
                        }
                    }
            }
            .sheet(isPresented: $showsManualEntry) {
                ManualConnectionSheet(model: model).dynamicTypeSize(typeSize)
            }
            .tabItem { Label(copy.tabCast, systemImage: "airplayvideo") }
            .tag(CastTab.cast)
            NavigationStack(path: $model.settingsPath) {
                SettingsView(model: model, hasWallpaperEntry: wallpaperDestination != nil)
                    .navigationDestination(for: SettingsRoute.self) { route in
                        switch route {
                        case .experiments: ExperimentsPage(model: model)
                        case .experimentChoice(let id): ExperimentChoicePage(model: model, id: id)
                        case .shortcuts: ShortcutsPage(model: model)
                        case .wallpaper:
                            if let wallpaperDestination {
                                wallpaperDestination()
                            }
                        }
                    }
            }
            .tabItem { Label(copy.tabSettings, systemImage: "gearshape") }
            .tag(CastTab.settings)
        }
        .sheet(isPresented: $model.showsWiFiEditor) {
            WiFiEditorSheet(model: model).dynamicTypeSize(typeSize)
        }
        .sheet(isPresented: $model.showsAddCar) {
            AddCarSheet(model: model).dynamicTypeSize(typeSize)
        }
        .modifier(CertificateFilePicker(model: model))
    }
}
#endif
