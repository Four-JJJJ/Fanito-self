import XCTest
@testable import Fanito

final class LocalizationTests: XCTestCase {
    /// 各语言词表的键要和简体中文一致，占位符类型和顺序也要一致，错了 String(format:) 会显示乱码甚至崩溃
    func testTranslationsMatchSimplifiedChineseKeysAndPlaceholders() throws {
        let reference = try table(.simplifiedChinese)
        for language in AppLanguage.allCases where language != .english && language != .simplifiedChinese {
            let translated = try table(language)
            XCTAssertEqual(Set(translated.keys), Set(reference.keys), "\(language.rawValue) 的键和 zh-Hans 不一致")
            for (key, value) in reference {
                guard let other = translated[key] else { continue }
                XCTAssertEqual(placeholders(other), placeholders(value), "\(language.rawValue) 占位符不一致：\(key)")
            }
            XCTAssertNotEqual(FanitoLocalization.string("Temperature", language: language), "Temperature")
        }
    }

    private func table(_ language: AppLanguage) throws -> [String: String] {
        let url = try XCTUnwrap(Bundle.main.url(
            forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language.rawValue
        ), "缺少 \(language.rawValue).lproj")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    /// 按参数序号整理占位符类型；`%1$@` 这种带序号的和顺序写法等价
    private func placeholders(_ format: String) -> [Int: String] {
        let regex = try! NSRegularExpression(
            pattern: #"%(?:(\d+)\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?([@dDiuUxXoOfFeEgGcCsSp%])"#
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
