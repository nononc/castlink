#if canImport(SwiftUI)
import CastLinkPresentation
import SwiftUI

struct ConnectionHelpView: View {
    let copy: CastCopy
    let bluetooth: Bool

    var body: some View {
        List {
            if bluetooth {
                let page = copy.onboardingPages[1]
                Section {
                    ForEach(Array(page.options.enumerated()), id: \.offset) { index, text in
                        Label(text, systemImage: OnboardingView.optionSymbols[index])
                    }
                } header: {
                    Text(copy.bluetoothPermissionTitle)
                } footer: {
                    if let note = page.note { Text(note) }
                }
            }
            Section {
                Label(copy.searchHint, systemImage: "wifi")
            } header: {
                Text(copy.wifi)
            }
        }
        .insetGroupedList()
        .navigationTitle(copy.connectionHelp)
        .inlineNavigationTitle()
    }
}
#endif
