import Foundation
import os

nonisolated enum AppLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case japanese = "ja"
    case russian = "ru"

    private nonisolated static let englishLocale = Locale(identifier: "en")
    private nonisolated static let simplifiedChineseLocale = Locale(identifier: "zh-Hans")
    private nonisolated static let japaneseLocale = Locale(identifier: "ja")
    private nonisolated static let russianLocale = Locale(identifier: "ru")

    nonisolated var id: String { rawValue }

    nonisolated var locale: Locale {
        switch self {
        case .english: Self.englishLocale
        case .simplifiedChinese: Self.simplifiedChineseLocale
        case .japanese: Self.japaneseLocale
        case .russian: Self.russianLocale
        }
    }

    /// 语言选择器里显示的名字，用该语言自己的写法
    nonisolated var title: String {
        switch self {
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .japanese: "日本語"
        case .russian: "Русский"
        }
    }
}

enum FanitoLocalization {
    nonisolated static let preferenceKey = "appLanguage"

    nonisolated static func explicitLanguage(in defaults: UserDefaults) -> AppLanguage? {
        defaults.string(forKey: preferenceKey).flatMap(AppLanguage.init(rawValue:))
    }

    nonisolated static func resolve(in defaults: UserDefaults, preferences: [String] = Locale.preferredLanguages) -> AppLanguage {
        if let saved = explicitLanguage(in: defaults) { return saved }
        let matches = Bundle.preferredLocalizations(from: AppLanguage.allCases.map(\.rawValue), forPreferences: preferences)
        return matches.first.flatMap(AppLanguage.init(rawValue:)) ?? .english
    }

    private nonisolated static let languageLock: OSAllocatedUnfairLock<AppLanguage> = {
        let lock = OSAllocatedUnfairLock(initialState: resolve(in: .standard))
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { _ in
            let updated = resolve(in: .standard)
            lock.withLock { $0 = updated }
        }
        return lock
    }()

    // 让 Foundation 同时加载普通字符串和复数规则，按应用语言选择资源包。
    private nonisolated static let bundles: [AppLanguage: Bundle] = {
        var result: [AppLanguage: Bundle] = [:]
        for language in AppLanguage.allCases {
            if let url = Bundle.main.url(forResource: language.rawValue, withExtension: "lproj") {
                result[language] = Bundle(url: url)
            }
        }
        return result
    }()

    nonisolated static var currentLanguage: AppLanguage {
        languageLock.withLock { $0 }
    }

    nonisolated static func setLanguage(_ language: AppLanguage?, in defaults: UserDefaults = .standard) {
        if let language {
            defaults.set(language.rawValue, forKey: preferenceKey)
        } else {
            defaults.removeObject(forKey: preferenceKey)
        }
        if defaults === UserDefaults.standard {
            let updated = resolve(in: defaults)
            languageLock.withLock { $0 = updated }
        }
    }

    nonisolated static func string(_ key: String, language: AppLanguage? = nil) -> String {
        bundles[language ?? currentLanguage]?.localizedString(forKey: key, value: nil, table: nil) ?? key
    }

    nonisolated static func format(_ key: String, _ arguments: CVarArg...) -> String {
        let language = currentLanguage
        return String(
            format: string(key, language: language),
            locale: language.locale,
            arguments: arguments
        )
    }
}
