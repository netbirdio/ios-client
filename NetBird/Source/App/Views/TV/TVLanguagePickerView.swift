import SwiftUI

#if os(tvOS)

struct TVLanguagePickerView: View {
    @ObservedObject private var store = AppLanguageStore.shared

    var body: some View {
        ZStack {
            TVGradientBackground()

            VStack(alignment: .leading, spacing: 30) {
                Text("Display Language")
                    .font(.system(size: 48, weight: .bold))
                    .foregroundColor(TVColors.textPrimary)

                if store.needsRestart {
                    Text("Close and reopen NetBird to use the new language.")
                        .font(.system(size: 22))
                        .foregroundColor(TVColors.textSecondary)
                }

                ScrollView {
                    VStack(spacing: 4) {
                        TVLanguageRow(title: String(localized: "System default"), selected: store.selectedTag == nil) {
                            store.select(nil)
                        }
                        ForEach(AppLanguage.supported) { language in
                            TVLanguageRow(title: language.nativeName, selected: store.isSelected(language)) {
                                store.select(language)
                            }
                        }
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 20)
                            .fill(Color.white.opacity(0.04))
                    )
                    .padding(.bottom, 50)
                }
            }
            .padding(80)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TVLanguageRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 20) {
                Text(title)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(isFocused ? .black : TVColors.textPrimary)

                Spacer()

                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(isFocused ? .black : .accentColor)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(isFocused ? Color.white : Color.clear)
            )
        }
        .buttonStyle(TVSettingsButtonStyle())
        .focused($isFocused)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#endif
