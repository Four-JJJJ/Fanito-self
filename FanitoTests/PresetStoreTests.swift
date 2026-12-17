import XCTest
@testable import Fanito

@MainActor
final class PresetStoreTests: XCTestCase {
    func testNewCustomIsHotspotAndAggregationEditSurvivesRestart() throws {
        let suite = "com.seaony.FanitoTests.presets.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var store = PresetStore(defaults: defaults)
        let custom = try XCTUnwrap(store.createPreset())
        XCTAssertNil(store.createPreset())
        for id in [custom, .builtIn(.balanced)] {
            var original = try XCTUnwrap(store.curve(for: id))
            XCTAssertEqual(original.aggregation, .hottest)
            original.aggregation = .average
            XCTAssertTrue(store.updateCurve(original, for: id))
            XCTAssertFalse(store.updateCurve(original, for: id))
            XCTAssertEqual(PresetStore(defaults: defaults).curve(for: id), original)
        }
        store.deletePreset(custom)
        XCTAssertNil(PresetStore(defaults: defaults).curve(for: custom))
        XCTAssertFalse(store.updateCurve(BuiltInCoolingPreset.balanced.factoryCurve, for: custom))
    }

    func testLegacyFactoryResetTakesNewFactoryKnots() throws {
        let suite = "com.seaony.FanitoTests.factory.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let points = [(40, 0), (55, 18), (70, 45), (85, 85), (95, 85)].map {
            FanCurvePoint(celsius: Double($0.0), percent: Double($0.1))
        }
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(points))
        let json = try JSONSerialization.data(withJSONObject: ["balanced": ["sensor": "maxChip", "points": raw]])
        defaults.set(json, forKey: FanPreferenceKey.builtInCurves)
        XCTAssertEqual(PresetStore(defaults: defaults).curve(for: .fallback), BuiltInCoolingPreset.balanced.factoryCurve)
        let saved = try XCTUnwrap(defaults.data(forKey: FanPreferenceKey.builtInCurves))
        let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(migrated["version"] as? Int, 2)
    }

    func testLegacyMigrationPreservesDamagedCustomRecordWhileUpgradingSibling() throws {
        let suite = "com.seaony.FanitoTests.damaged.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = CustomCoolingPreset(name: "Valid", curve: BuiltInCoolingPreset.strong.factoryCurve)
        let item = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first))
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "presets": [item, ["name": "Damaged"]]])
        defaults.set(data, forKey: FanPreferenceKey.customPresets)
        let store = PresetStore(defaults: defaults)
        XCTAssertEqual(store.customPresets.map(\.id), [first.id])
        XCTAssertEqual(store.customPresets.first?.curve.aggregation, .average)
        let migrated = try XCTUnwrap(defaults.data(forKey: FanPreferenceKey.customPresets))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertEqual(payload["version"] as? Int, 2)
        let items = try XCTUnwrap(payload["presets"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["name"] as? String }, ["Valid", "Damaged"])
        XCTAssertEqual((items.first?["curve"] as? [String: Any])?["aggregation"] as? String, "average")
    }
}
