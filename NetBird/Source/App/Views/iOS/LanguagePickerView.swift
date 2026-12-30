import SwiftUI

#if os(iOS)

struct LanguagePickerView: View {
    @ObservedObject private var store = AppLanguageStore.shared

    var body: some View {
        List {
            Section {
                row(title: String(localized: "System default"), selected: store.selectedTag == nil) {
                    store.select(nil)
                }
                ForEach(AppLanguage.supported) { language in
                    row(title: language.nativeName, selected: store.isSelected(language)) {
                        store.select(language)
                    }
                }
            } footer: {
                if store.needsRestart {
                    Text("Close and reopen NetBird to use the new language.")
                }
            }
        }
        .navigationTitle("Display Language")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .foregroundColor(Color("TextPrimary"))
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#endif
