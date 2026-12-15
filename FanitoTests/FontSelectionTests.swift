import AppKit
import XCTest
@testable import Fanito

@MainActor
final class FontSelectionTests: XCTestCase {
    func testSelectionSurvivesReloadAndCanReturnToSystem() throws {
        let suite = "com.seaony.FanitoTests.fonts"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let original = FanitoFont.family
        defer {
            FanitoFont.select(original, defaults: defaults)
            defaults.removePersistentDomain(forName: suite)
        }

        FanitoFont.select("", defaults: defaults)
        let system = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        XCTAssertEqual(NSFont.fanitoDigits(ofSize: 12, weight: .semibold), system)
        let families = FanitoFont.options().map { $0.0 }
        XCTAssertEqual(families.first, "")
        XCTAssertFalse(families.contains("Bodoni Ornaments"))
        XCTAssertFalse(families.contains("Apple Color Emoji"))
        for name in ["Menlo", "Helvetica Neue"] {
            FanitoFont.select(name, defaults: defaults)
            XCTAssertEqual(FanitoFont.stored(in: defaults), name)
            XCTAssertEqual(SettingsLabel("Fanito").font?.familyName, name)
            XCTAssertEqual(PanelButton(title: "Manual") {}.font?.familyName, name)
            let label = NSFont.fanitoDigits(ofSize: 12, weight: .semibold)
            XCTAssertEqual(label.familyName, name)
            XCTAssertLessThanOrEqual(("5789 rpm" as NSString).size(withAttributes: [.font: label]).height, 16)
        }
        FanitoFont.select("", defaults: defaults)
        XCTAssertNil(defaults.object(forKey: PreferenceKey.fontFamily))
        XCTAssertEqual(NSFont.fanitoDigits(ofSize: 12, weight: .semibold), system)
        defaults.set("Fanito Missing Font", forKey: PreferenceKey.fontFamily)
        XCTAssertEqual(FanitoFont.stored(in: defaults), "")
    }
}
