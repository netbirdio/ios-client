import Combine
import Foundation

struct AppLanguage: Identifiable, Hashable {
    let tag: String
    let nativeName: String

    var id: String { tag }

    static let supported: [AppLanguage] = [
        AppLanguage(tag: "en", nativeName: "English (US)"),
        AppLanguage(tag: "uk", nativeName: "Українська"),
        AppLanguage(tag: "de", nativeName: "Deutsch"),
        AppLanguage(tag: "hu", nativeName: "Magyar"),
        AppLanguage(tag: "ru", nativeName: "Русский"),
        AppLanguage(tag: "es", nativeName: "Español"),
        AppLanguage(tag: "fr", nativeName: "Français"),
        AppLanguage(tag: "it", nativeName: "Italiano"),
        AppLanguage(tag: "pt", nativeName: "Português"),
        AppLanguage(tag: "zh-Hans", nativeName: "简体中文"),
        AppLanguage(tag: "ja", nativeName: "日本語"),
    ]

    func matches(_ otherTag: String) -> Bool {
        let candidate = otherTag.replacingOccurrences(of: "_", with: "-").lowercased()
        let own = tag.lowercased()
        return candidate == own || candidate.hasPrefix(own + "-")
    }
}

final class AppLanguageStore: ObservableObject {
    static let shared = AppLanguageStore()

    private static let languagesKey = "AppleLanguages"

    @Published private(set) var selectedTag: String?
    private let launchTag: String?

    private init() {
        let stored = Self.storedTag()
        selectedTag = stored
        launchTag = stored
    }

    var needsRestart: Bool {
        selectedTag != launchTag
    }

    var selectionName: String {
        guard let tag = selectedTag else {
            return String(localized: "System default")
        }
        if let language = AppLanguage.supported.first(where: { $0.matches(tag) }) {
            return language.nativeName
        }
        return Locale(identifier: tag).localizedString(forIdentifier: tag) ?? tag
    }

    func isSelected(_ language: AppLanguage) -> Bool {
        guard let tag = selectedTag else { return false }
        return language.matches(tag)
    }

    func select(_ language: AppLanguage?) {
        if let language {
            UserDefaults.standard.set([language.tag], forKey: Self.languagesKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.languagesKey)
        }
        selectedTag = language?.tag
    }

    private static func storedTag() -> String? {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let tags = UserDefaults.standard.persistentDomain(forName: bundleID)?[languagesKey] as? [String],
              let first = tags.first else {
            return nil
        }
        return AppLanguage.supported.first(where: { $0.matches(first) })?.tag ?? first
    }
}
