#if canImport(SwiftUI)
import CastLinkAppCore
import CastLinkCore
import CastLinkPresentation
import Foundation
import SwiftUI

#if os(iOS) && canImport(AppIntents)
import AppIntents
#endif

/// 设置：只放现在就有地方生效的项。
@MainActor
struct SettingsView: View {
    @ObservedObject var model: CastViewModel
    var hasWallpaperEntry = false
    @Environment(\.openURL) private var openURL
    @State private var confirmsClearingDiagnostics = false

    // 分成几组各自成一个属性：整页写成一个结果构造器表达式，类型检查会超时。
    var body: some View {
        let copy = model.copy
        // 调试启动参数 `-CastLinkSettings diagnostics`：「诊断信息」那一组和它下面「实验功能」那一行提到最前面画
        // （画法一样，只是位置），好在模拟器里截图——那里滚不了屏。平常它们在页尾、「关于」上面。
        let diagnosticsFirst = model.settingsStart == .diagnostics
        // `-CastLinkSettings certificate`：同样的办法把「MFi 证书」那一组和「关于」提到最前面画——自带证书的包里
        // 这两处都没有证书（那一组不出现、「关于」里没有那一行），不带证书的包里都有，截图要看得到
        let certificateFirst = model.settingsStart == .certificate
        let bluetooth = model.presentation.bluetoothPermissionRow(
            model.bluetoothAvailability, in: model.snapshot)
        Form {
            if let bluetooth { BluetoothPermissionSection(row: bluetooth) }
            if diagnosticsFirst {
                diagnosticsSection
                experimentsEntrySection
            }
            if certificateFirst {
                CertificateSettingsSection(model: model)
                aboutSection
            }
            protocolSection
            videoSection
            previewSection
            audioSection
            backgroundSections
            shortcutsSection
            trailingSections(diagnosticsFirst: diagnosticsFirst, certificateFirst: certificateFirst)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(copy.settingsTitle)
        .onDisappear { model.certificatePageDisappeared() }
        // 和「移除 MFi 证书」那个确认框一个样子：不要标题，一句正文说清后果，红色按钮，取消。
        .confirmationDialog(
            copy.clearDiagnostics, isPresented: $confirmsClearingDiagnostics, titleVisibility: .hidden
        ) {
            Button(copy.clearDiagnosticsConfirm, role: .destructive) { model.clearDiagnostics() }
            Button(copy.cancel, role: .cancel) {}
        } message: {
            Text(copy.clearDiagnosticsMessage(mentionsCertificate: model.certificateImporter != nil))
        }
    }

    /// 页尾那几组，照平常的次序：MFi 证书、诊断信息和实验功能、关于。被调试启动参数提到最前面画的不在这里再画一遍。
    /// 单拿出来是为了上面那一页的结果构造器里直接摆的项不超过十个。
    @ViewBuilder
    private func trailingSections(diagnosticsFirst: Bool, certificateFirst: Bool) -> some View {
        if hasWallpaperEntry { wallpaperSection }
        if !certificateFirst { CertificateSettingsSection(model: model) }
        if !diagnosticsFirst {
            diagnosticsSection
            experimentsEntrySection
        }
        if !certificateFirst { aboutSection }
    }

    private var videoSection: some View {
        let copy = model.copy
        return Section {
            Picker(selection: frameRate) {
                ForEach(
                    CastPresentation.frameRateOptions(current: model.snapshot.settings.maxFrameRate),
                    id: \.self
                ) {
                    value in
                    Text(copy.framesPerSecond(String(value))).tag(value)
                }
            } label: {
                Label {
                    Text(copy.maxFrameRate)
                } icon: {
                    SymbolTile(symbol: "speedometer", tint: .indigo)
                }
            }
            // 只有几档：点一下就地弹出来选，不另进一页
            .pickerStyle(.menu)
            .modifier(ReadableMenu(title: copy.maxFrameRate))
            Picker(selection: resolution) {
                ForEach(CastSettings.Resolution.allCases, id: \.self) { value in
                    Text(copy.resolutionName(value)).tag(value)
                }
            } label: {
                Label {
                    Text(copy.resolutionLimit)
                } icon: {
                    SymbolTile(symbol: "aspectratio", tint: .indigo)
                }
            }
            // 和上面那一行一个样：就地弹出来选
            .pickerStyle(.menu)
            .modifier(ReadableMenu(title: copy.resolutionLimit))
        } header: {
            Text(copy.video)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(copy.frameRateFooter)
                Text(copy.resolutionFooter)
            }
        }
    }

    /// 「首页显示投屏画面」：当场生效。
    private var previewSection: some View {
        let copy = model.copy
        return Section {
            Toggle(isOn: showsPreview) {
                Label {
                    Text(copy.previewToggle).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    SymbolTile(symbol: "display", tint: .indigo)
                }
            }
        } footer: {
            Text(copy.previewFooter)
        }
    }

    private var showsPreview: Binding<Bool> {
        Binding(
            get: { model.snapshot.settings.showsPreview },
            set: { model.setShowsPreview($0) })
    }

    /// 「声音」那一栏的两组。合成一个属性：上面那一页的结果构造器里直接摆的项不超过十个。
    ///
    /// 「投屏时传输声音」：对下一次投屏生效。传整份快照：正投着的时候拨了，
    /// 页脚说这一遍照开投时的走（`CastPresentation.audioSetting`）。
    /// 「通话和 Siri 使用车机」紧跟在它下面，各有各的页脚：没注册车载界面那种内容源的没有这一组
    /// （`CastPresentation.voiceSetting` 给 nil）。
    @ViewBuilder private var audioSection: some View {
        let row = model.presentation.audioSetting(model.snapshot)
        Section {
            Toggle(isOn: sendsAudio(row)) {
                Label {
                    Text(row.title).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    SymbolTile(symbol: "speaker.wave.2.fill", tint: .pink)
                }
            }
        } header: {
            Text(row.header)
        } footer: {
            Text(row.footer)
        }
        if let voice = model.presentation.voiceSetting(model.snapshot) {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { voice.isOn },
                        set: { model.setVoiceThroughCar($0) })
                ) {
                    Label {
                        Text(voice.title).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        SymbolTile(symbol: "phone.fill", tint: .pink)
                    }
                }
                // 置灰的那一种：开关照存着的值画、拨不动；页脚已经换成了原因。
                .disabled(!voice.isEnabled)
            } footer: {
                Text(voice.footer)
            }
        }
    }

    /// 通话把后台的 App 挂起这件事的两道：「通话期间保持运行」管不被挂起，「恢复后重新连接」管挂起过之后。各是
    /// 一组（各有各的页脚）。合成一个属性：上面那一页的结果构造器里直接摆的项不超过十个。
    @ViewBuilder private var backgroundSections: some View {
        // 没接定位那一头的（裁掉了同机源的包、演示）没有这一组：那样的包里也没有保活，选哪一档都没有人去办。
        if model.locationAccessSource != nil { callKeepAliveSection }
        // 没注册车载界面那种内容源的没有这一组（`CastPresentation.reconnectSetting` 给 nil）。
        if let row = model.presentation.reconnectSetting(model.snapshot) {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { row.isOn },
                        set: { model.setReconnectsAfterResume($0) })
                ) {
                    Label {
                        Text(row.title).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        SymbolTile(symbol: "arrow.triangle.2.circlepath", tint: .blue)
                    }
                }
                // 置灰的那一种：开关照存着的值画、拨不动；页脚已经换成了原因。
                .disabled(!row.isEnabled)
            } footer: {
                Text(row.footer)
            }
        }
    }

    /// 「通话期间保持运行」：三档里选一档，对下一次投屏生效（`CastPresentation.callKeepAliveSetting`）。选着
    /// 「使用定位」而没有定位权限的：页脚上面多一句提醒的颜色的话（这一档这会儿不生效），那一行下面多一个
    /// 按钮——还没问过的点了弹系统的询问，不许用的去系统设置里这个 App 的那一页。
    private var callKeepAliveSection: some View {
        let row = model.presentation.callKeepAliveSetting(
            model.snapshot.settings, access: model.locationAccess)
        return Section {
            Picker(
                selection: Binding(
                    get: { row.selected },
                    set: { model.setCallKeepAlive($0) })
            ) {
                ForEach(row.options) { option in
                    Text(option.title).tag(option.id)
                }
            } label: {
                Label {
                    Text(row.title)
                } icon: {
                    SymbolTile(symbol: "phone.circle.fill", tint: .blue)
                }
            }
            // 只有三档：点一下就地弹出来选，不另进一页
            .pickerStyle(.menu)
            .modifier(ReadableMenu(title: row.title))
            if let action = row.action {
                Button(action.title) {
                    switch action {
                    case .requestAccess: model.requestLocationAccess()
                    case .openSystemSettings:
                        if let url = SystemSettings.url { openURL(url) }
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let warning = row.warning {
                    Text(warning).foregroundStyle(Color.orange)
                }
                Text(row.footer)
            }
        }
    }

    /// 「快捷指令」：一行，点进去是前台投屏、后台投屏两种方式各自建自动化的步骤（`ShortcutsPage`）。操作本身在
    /// 系统的「快捷指令」里，一直可用，这里没有开关。
    private var shortcutsSection: some View {
        let copy = model.copy
        return Section {
            NavigationLink(value: SettingsRoute.shortcuts) {
                Label {
                    Text(copy.shortcutsTitle)
                } icon: {
                    SymbolTile(symbol: "square.stack.3d.up.fill", tint: .indigo)
                }
            }
        } footer: {
            Text(copy.shortcutsFooter)
        }
    }

    /// 「修改壁纸」：由宿主组合根通过通用插槽注入独立壁纸子包页面，未装配时不展示此行。
    private var wallpaperSection: some View {
        let copy = model.copy
        return Section {
            NavigationLink(value: SettingsRoute.wallpaper) {
                Label {
                    Text(copy.wallpaperTitle)
                } icon: {
                    SymbolTile(symbol: "photo.on.rectangle.angled", tint: .indigo)
                }
            }
        } footer: {
            Text(copy.wallpaperFooter)
        }
    }

    private func sendsAudio(_ row: AudioSettingRow) -> Binding<Bool> {
        Binding(
            get: { row.isOn },
            set: { model.setSendsAudio($0) })
    }

    /// 「投屏协议」：EasyConn / CarLife / 浏览器下拉选一个，首页只搜这一种。投着的时候是灰的。
    private var protocolSection: some View {
        let copy = model.copy
        let choice = model.presentation.protocolChoice(
            model.snapshot.receiverProtocols, selected: model.snapshot.selectedReceiverProtocol,
            casting: model.snapshot.session != nil)
        return Section {
            Picker(selection: receiverProtocol) {
                ForEach(choice.options) { option in
                    Text(option.title).tag(Optional(option.id))
                }
            } label: {
                Label {
                    Text(copy.castProtocol)
                } icon: {
                    SymbolTile(symbol: "dot.radiowaves.left.and.right", tint: .blue)
                }
            }
            .pickerStyle(.menu)
            .disabled(!choice.enabled)
            .modifier(ReadableMenu(title: copy.castProtocol))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let lockedNote = choice.lockedNote { Text(lockedNote) }
                Text(choice.explanation)
            }
        }
    }

    private var receiverProtocol: Binding<SinkID?> {
        Binding(
            get: { model.snapshot.selectedReceiverProtocol },
            set: { id in
                if let id { model.selectReceiverProtocol(id) }
            })
    }

    @ViewBuilder private var diagnosticsSection: some View {
        let copy = model.copy
        if let file = model.diagnosticsFile {
            Section {
                ExportDiagnosticsLink(file: file, title: copy.exportAllDiagnostics, copy: copy)
                // 正投着不让清：这一遍开头的记录没了，剩下半截读不了。带图标：和上面两行的字从同一条线起
                // （原来只有字、顶着左边，模拟器截图上和上面两行对不齐）
                Button(role: .destructive) {
                    confirmsClearingDiagnostics = true
                } label: {
                    Label(copy.clearDiagnostics, systemImage: "trash")
                }
                .disabled(!model.canClearDiagnostics)
            } header: {
                Text(copy.diagnostics)
            } footer: {
                if model.canClearDiagnostics {
                    Text(copy.diagnosticsExportFooter)
                } else {
                    Text(
                        [copy.diagnosticsExportFooter, copy.clearDiagnosticsWhileCasting].joined(
                            separator: "\n"))
                }
            }
        }
    }

    /// 「关于」：版本、许可；组合根接了配件证书这件事时多一行，说装的是哪一种包（内置的 / 要导入的）、证书现在怎样。
    /// 「实验功能」那一行（放在二级页面）：设置页上只有这一行，行尾写开了几项
    /// （一项都没开不写），点进去是各项（`ExperimentsPage`）。正式包里也有；没有在试的功能时这一行不出现。
    @ViewBuilder private var experimentsEntrySection: some View {
        if let entry = model.presentation.experimentsEntry(model.snapshot.settings.experiments) {
            Section {
                NavigationLink(value: SettingsRoute.experiments) {
                    LabeledContent {
                        if let value = entry.value { Text(value) }
                    } label: {
                        Label(entry.title, systemImage: "testtube.2")
                    }
                }
            }
        }
    }

    private var aboutSection: some View {
        let copy = model.copy
        return Section(copy.about) {
            // 长按能拷：报问题时把提交号发给我们。
            AdaptiveValueLine {
                Text(copy.version)
            } value: {
                Text(Self.appVersion).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let certificate = model.presentation.certificateAbout(
                model.snapshot, canImport: model.certificateImporter != nil, now: Date())
            {
                SpokenLabeledContent(title: certificate.title, value: certificate.value, copy: copy)
            }
            SpokenLabeledContent(title: copy.license, value: "AGPL-3.0", copy: copy)
            RepositoryLinkRow(link: model.presentation.repositoryLink) { openURL($0) }
        }
    }

    private var frameRate: Binding<Int> {
        Binding(
            get: { model.snapshot.settings.maxFrameRate },
            set: { model.setMaxFrameRate($0) })
    }

    private var resolution: Binding<CastSettings.Resolution> {
        Binding(
            get: { model.snapshot.settings.resolution },
            set: { model.setResolution($0) })
    }

    /// 提交号 + 编译时间（`AppBuildStamp`，这一行用不带年份的短写法）；构建时没给的话退回版本号。
    private static var appVersion: String {
        AppBuildStamp(info: Bundle.main.infoDictionary ?? [:]).shortDisplay
    }
}

/// 大字时让标题独占一行。保留系统菜单及其选中值，旁白仍只读一次标题。
private struct ReadableMenu: ViewModifier {
    let title: String
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                content.labelsHidden().accessibilityLabel(title).frame(minHeight: 44)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            content.fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 设置页「关于」里的源代码仓库一行：点了由系统浏览器打开完整地址，不随投屏置灰。
@MainActor
struct RepositoryLinkRow: View {
    let link: RepositoryLink
    let open: (URL) -> Void

    func tap() {
        open(link.url)
    }

    var body: some View {
        Button(action: tap) {
            AdaptiveValueLine {
                Text(link.title).foregroundStyle(Color.primary)
            } value: {
                HStack(spacing: 6) {
                    Text(link.display)
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isLink)
        .accessibilityHint(link.accessibilityHint)
    }
}

/// 「实验功能」那一页（设置页上那一行点进去）：做完了、真机还没验过的功能，一项一个开关（或者几档里选一档），
/// 照 `Experiments.all` 画，一项都没开也是这几行。每一行的字和「拨了之后什么时候算数」那一句是展示层拼好的
/// （`CastPresentation.experimentRows`）；页脚说这些还在测试、更改过默认设置的会记入诊断。
@MainActor
struct ExperimentsPage: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        let copy = model.copy
        // 照整份设置画（支持按其他设置联动置灰的实验项）。
        let rows = model.presentation.experimentRows(model.snapshot.settings)
        Form {
            Section {
                ForEach(rows) { row in
                    ExperimentRowView(model: model, row: row)
                }
            } footer: {
                Text(copy.experimentsFooter)
            }
        }
        .navigationTitle(copy.experimentsSection)
        .inlineNavigationTitle()
    }
}

/// 「快捷指令」那一页（设置页那一行点进去，`CastPresentation.shortcutGuide`）：最上面一句说明；前台投屏、
/// 后台投屏各一组——组头是名字和一句它是什么，下面是编了号的几步；最后是一句补充和系统给的「在快捷指令中
/// 打开」按钮——点了到「快捷指令」里 CastLink 那一栏。自动化要用户在「快捷指令」里自己建，App 代建不了。
@MainActor
struct ShortcutsPage: View {
    @ObservedObject var model: CastViewModel

    var body: some View {
        let guide = model.presentation.shortcutGuide()
        return Form {
            Section {
                Text(guide.intro)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(guide.ways) { way in
                Section {
                    ForEach(Array(way.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(index + 1).")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .accessibilityHidden(true)
                            Text(step)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(way.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(way.summary)
                    }
                    .textCase(nil)
                }
            }
            Section {
                #if os(iOS) && canImport(AppIntents)
                ShortcutsLink()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                #endif
            } header: {
                Text(guide.footer)
                    .textCase(nil)
            }
        }
        .navigationTitle(guide.title)
        .inlineNavigationTitle()
    }
}

/// 「实验功能」那一页的一行。开关那一种：标题，下面一句说明（脚注字号、次要色、可折行），右边开关；
/// 几选一那一种：标题、右边当前那一档，下面同样一句说明，点进去选。几选一的也要带说明：它夹在一排开关中间，
/// 只有标题和当前那一档时看着像一行现状，不像要点进去选的（实车上这一行一次没被点进去过）。
@MainActor
private struct ExperimentRowView: View {
    @ObservedObject var model: CastViewModel
    let row: ExperimentRow

    var body: some View {
        switch row.control {
        case .toggle(let isOn):
            Toggle(isOn: Binding(get: { isOn }, set: { model.setExperiment(row.id, on: $0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                    Text(row.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // 置灰的那一行：开关照存着的值画、拨不动；说明那一句已经换成了原因。
            .disabled(!row.isEnabled)
        case .choice(let options, let selected):
            NavigationLink(value: SettingsRoute.experimentChoice(row.id)) {
                VStack(alignment: .leading, spacing: 2) {
                    AdaptiveValueLine {
                        Text(row.title)
                    } value: {
                        Text(options.first { $0.id == selected }?.label ?? selected)
                            .foregroundStyle(.secondary)
                    }
                    Text(row.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// 「实验功能」里几选一的那一项点进去的那一页：各档一行、当前那一档打勾；页脚是那一句说明和「拨了之后什么时候
/// 算数」。当前选的从视图模型现读，选了当场跟着变。
@MainActor
struct ExperimentChoicePage: View {
    @ObservedObject var model: CastViewModel
    let id: String

    var body: some View {
        let row = model.presentation.experimentRows(model.snapshot.settings.experiments).first { $0.id == id }
        Form {
            if let row, case .choice(let options, let selected) = row.control {
                Section {
                    ForEach(options) { option in
                        Button {
                            model.chooseExperiment(id, option.id)
                        } label: {
                            HStack {
                                // 各档的字是正文的颜色、只有勾是强调色（系统「设置」里的选项就是这样）。写成
                                // `.foregroundStyle(.primary)` 不行：按钮里的「主要」一级就是强调色，模拟器截图上字是蓝的
                                Text(option.label).foregroundStyle(Color.primary)
                                Spacer()
                                if option.id == selected {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                } footer: {
                    Text(row.note)
                }
            }
        }
        .navigationTitle(row?.title ?? "")
        // 推进来的页面用小标题，和别的二级页一样。漏了这一句时这一页跟着设置页用大标题：模拟器截图上（一起来就
        // 停在这一页、又刚从横屏转回来）大标题没收好，压在头一档那一行上，字看不见
        .inlineNavigationTitle()
    }
}
#endif
