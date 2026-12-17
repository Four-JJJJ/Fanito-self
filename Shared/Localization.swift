import Foundation
import os

enum AppLanguage: String, CaseIterable, Identifiable {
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

    private nonisolated static let languageLock: OSAllocatedUnfairLock<AppLanguage> = {
        let initial = AppLanguage(
            rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? AppLanguage.english.rawValue
        ) ?? .english
        let lock = OSAllocatedUnfairLock(initialState: initial)
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: nil
        ) { _ in
            let updated = AppLanguage(
                rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? AppLanguage.english.rawValue
            ) ?? .english
            lock.withLock { $0 = updated }
        }
        return lock
    }()

    /// 各语言词表首次用到时一次性加载到内存，避免每次 UI 刷新都查磁盘 `.lproj` 路径和创建 `Bundle`
    private nonisolated static let simplifiedChineseTable = loadTable(.simplifiedChinese)
    private nonisolated static let japaneseTable = loadTable(.japanese)
    private nonisolated static let russianTable = loadTable(.russian)

    private nonisolated static func loadTable(_ language: AppLanguage) -> [String: String] {
        guard let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
              let stringsPath = Bundle(path: path)?.path(forResource: "Localizable", ofType: "strings"),
              let dict = NSDictionary(contentsOfFile: stringsPath) as? [String: String]
        else {
            return [:]
        }
        return dict
    }

    nonisolated static var currentLanguage: AppLanguage {
        languageLock.withLock { $0 }
    }

    nonisolated static func setLanguage(_ language: AppLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: preferenceKey)
        languageLock.withLock { $0 = language }
    }

    nonisolated static func string(_ key: String, language: AppLanguage? = nil) -> String {
        let selectedLanguage = language ?? currentLanguage
        switch selectedLanguage {
        case .english:
            return key
        case .simplifiedChinese:
            return simplifiedChineseTable[key] ?? key
        case .japanese:
            return japaneseTable[key] ?? key
        case .russian:
            return russianTable[key] ?? key
        }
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
