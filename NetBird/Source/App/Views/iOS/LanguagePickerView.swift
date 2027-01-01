import SwiftUI

#if os(iOS)

struct LanguagePickerView: View {
    @ObservedObject private var store = AppLanguageStore.shared
    @State private var showRestartAlert = false

    var body: some View {
        List {
            Section {
                row(title: String(localized: "System default"), selected: store.selectedTag == nil) {
                    select(nil)
                }
                ForEach(AppLanguage.supported) { language in
                    row(title: language.nativeName, selected: store.isSelected(language)) {
                        select(language)
                    }
                }
            }
        }
        .navigationTitle("Display Language")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Display Language", isPresented: $showRestartAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Close and reopen NetBird to use the new language.")
        }
    }

    private func select(_ language: AppLanguage?) {
        let previous = store.selectedTag
        store.select(language)
        showRestartAlert = store.selectedTag != previous && store.needsRestart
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
