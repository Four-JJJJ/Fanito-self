import XCTest
@testable import Fanito

final class LocalizationTests: XCTestCase {
    func testProcessPlurals() {
        for (language, expected) in [
            (AppLanguage.english, ["Other 0 processes", "Other 1 process", "Other 2 processes", "Other 5 processes", "Other 21 processes"]),
            (.russian, ["Ещё 0 процессов", "Ещё 1 процесс", "Ещё 2 процесса", "Ещё 5 процессов", "Ещё 21 процесс"])
        ] {
            let format = FanitoLocalization.string("Other %d processes", language: language)
            XCTAssertEqual([0, 1, 2, 5, 21].map { String(format: format, locale: language.locale, $0) }, expected)
        }
    }

    func testSystemDefaultAndSavedLanguage() throws {
        let suite = "FanitoTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (preferences, expected) in [(["ja-JP"], AppLanguage.japanese), (["zh-CN"], .simplifiedChinese),
                                        (["fr-FR", "ru-RU"], .russian), (["en-US"], .english), (["fr"], .english)] {
            XCTAssertEqual(FanitoLocalization.resolve(in: defaults, preferences: preferences), expected)
            XCTAssertNil(defaults.object(forKey: "appLanguage"))
        }
        defaults.set("en", forKey: "appLanguage")
        XCTAssertEqual(FanitoLocalization.resolve(in: defaults, preferences: ["ja"]), .english)
        FanitoLocalization.setLanguage(.russian, in: defaults)
        XCTAssertEqual(FanitoLocalization.resolve(in: defaults, preferences: ["ja"]), .russian)
        FanitoLocalization.setLanguage(nil, in: defaults)
        XCTAssertNil(defaults.object(forKey: "appLanguage"))
        XCTAssertEqual(FanitoLocalization.resolve(in: defaults, preferences: ["ja"]), .japanese)
    }

    func testCompiledResourcesAndPlaceholders() throws {
        let supported = Set(AppLanguage.allCases.map(\.rawValue))
        let declared = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleLocalizations"] as? [String])
        XCTAssertEqual(Set(declared), supported)
        XCTAssertNil(Bundle.main.infoDictionary?["NSAppleEventsUsageDescription"])
        let entries = try catalog()
        for (key, entry) in entries {
            let translations = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
            XCTAssertEqual(Set(translations.keys), supported, key)
            for (code, translation) in translations {
                let variations = translation["variations"] as? [String: Any]
                let plurals = variations?["plural"] as? [String: [String: Any]]
                if let plurals {
                    let categories = code == "ru" ? ["one", "few", "many", "other"] : ["one", "other"]
                    XCTAssertEqual(Set(plurals.keys), Set(categories), key)
                }
                for item in plurals.map({ Array($0.values) }) ?? [translation] {
                    let unit = try XCTUnwrap(item["stringUnit"] as? [String: String])
                    let value = try XCTUnwrap(unit["value"])
                    XCTAssertFalse(value.isEmpty, key)
                    XCTAssertEqual(placeholders(value), placeholders(key), "\(code) \(key)")
                }
            }
        }

        for language in AppLanguage.allCases {
            let folder = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("\(language.rawValue).lproj")
            func resource(_ filename: String) throws -> [String: Any] {
                let data = try Data(contentsOf: folder.appendingPathComponent(filename))
                return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            }
            let info = try resource("InfoPlist.strings")
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Fanito")
            let plain = try resource("Localizable.strings")
            let plural = language == .english || language == .russian ? try resource("Localizable.stringsdict") : [:]
            XCTAssertEqual(Set(plain.keys).union(plural.keys), Set(entries.keys), language.rawValue)
            for (key, value) in plain where plural[key] == nil {
                XCTAssertEqual(FanitoLocalization.string(key, language: language), value as? String, key)
            }
        }
    }

    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func catalog() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: root.appendingPathComponent("Shared/Localizable.xcstrings"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["sourceLanguage"] as? String, "en")
        return try XCTUnwrap(json["strings"] as? [String: [String: Any]])
    }

    func testCatalogHasNoUnusedKeysOrMissingLiteralCalls() throws {
        let keys = Set(try catalog().keys)
        // 菜单、通知和传感器的键经变量传递，外观名由枚举值生成。
        var literals = Set(AppAppearance.allCases.map { $0.rawValue.capitalized })
        let calls = try NSRegularExpression(pattern: #"FanitoLocalization\.(?:format|string)\(\s*"([^"\n]+)""#)
        let quoted = try NSRegularExpression(pattern: #""([^"\n]*)""#)
        for directory in ["Fanito", "Shared", "FanControlShared", "FanitoHelper"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: root.appendingPathComponent(directory), includingPropertiesForKeys: nil
            ))
            for case let url as URL in files where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8) as NSString
                func matches(_ regex: NSRegularExpression) -> [String] {
                    regex.matches(in: source as String, range: NSRange(location: 0, length: source.length))
                        .map { source.substring(with: $0.range(at: 1)) }
                }
                literals.formUnion(matches(quoted))
                for key in matches(calls) {
                    XCTAssertTrue(keys.contains(key), "\(url.lastPathComponent) 缺少 \(key)")
                }
            }
        }
        XCTAssertEqual(keys.subtracting(literals), [])
    }

    /// 按参数序号整理占位符类型；`%1$@` 这种带序号的和顺序写法等价
    private func placeholders(_ format: String) -> [Int: String] {
        let regex = try! NSRegularExpression(
            pattern: #"%(?:(\d+)\$)?[-+#0]*\d*(?:\.\d+)?((?:hh|h|ll|l|q|z|t|j)?[@dDiuUxXoOfFeEgGcCsSp%])"#
        )
        let text = format as NSString
        var result: [Int: String] = [:]
        var next = 1
        for match in regex.matches(in: format, range: NSRange(location: 0, length: text.length)) {
            let type = text.substring(with: match.range(at: 2))
            guard type != "%" else { continue }
            if match.range(at: 1).location != NSNotFound {
                result[Int(text.substring(with: match.range(at: 1)))!] = type
            } else {
                result[next] = type
                next += 1
            }
        }
        return result
    }
}
