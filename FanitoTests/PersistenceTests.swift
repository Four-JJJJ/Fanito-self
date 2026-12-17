import XCTest
@testable import Fanito

@MainActor
final class PersistenceTests: XCTestCase {
    private let suite = "com.seaony.FanitoTests.persistence"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testLegacyPresetsMigrateToExplicitAverageWithoutDroppingExistingIDs() throws {
        let presets = ["First", "Second"].map { CustomCoolingPreset(name: $0, curve: BuiltInCoolingPreset.quiet.factoryCurve) }
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(presets)) as? [[String: Any]])
        let legacy = try records.map { record in
            var copy = record
            var curve = try XCTUnwrap(record["curve"] as? [String: Any])
            curve.removeValue(forKey: "aggregation")
            copy["curve"] = curve
            return copy
        }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "presets": legacy])
        defaults.set(data, forKey: FanPreferenceKey.customPresets)
        let saved = CustomCoolingPresetStore.load(defaults: defaults)
        XCTAssertEqual(saved.map(\.id), presets.map(\.id))
        XCTAssertEqual(saved.map(\.curve.points), presets.map(\.curve.points))
        let migrated = try XCTUnwrap(defaults.data(forKey: FanPreferenceKey.customPresets))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertEqual(payload["version"] as? Int, 2)
        let items = try XCTUnwrap(payload["presets"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { ($0["curve"] as? [String: Any])?["aggregation"] as? String }, ["average", "average"])
        XCTAssertEqual(CustomCoolingPresetStore.load(defaults: defaults), saved)
        XCTAssertEqual(defaults.data(forKey: FanPreferenceKey.customPresets), migrated)
    }

    func testBuiltInMigrationSurvivesDamagedSiblingAndVanishedIDHasNoCurve() throws {
        let edited = BuiltInCoolingPreset.strong.factoryCurve
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(edited)) as? [String: Any])
        legacy.removeValue(forKey: "aggregation")
        let data = try JSONSerialization.data(withJSONObject: ["quiet": legacy, "balanced": ["sensor": "bad"]])
        defaults.set(data, forKey: FanPreferenceKey.builtInCurves)
        let controller = FanController(helper: FakeHelper(), serviceManager: FakeServiceManager(), defaults: defaults)
        let recovered = try XCTUnwrap(controller.curve(for: .builtIn(.quiet)))
        XCTAssertEqual(recovered.points, edited.points)
        XCTAssertNil(controller.curve(for: .custom(UUID())))
        let migrated = try XCTUnwrap(defaults.data(forKey: FanPreferenceKey.builtInCurves))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: migrated) as? [String: Any])
        XCTAssertEqual(payload["version"] as? Int, 2)
        let curves = try XCTUnwrap(payload["curves"] as? [String: [String: Any]])
        XCTAssertEqual(curves["quiet"]?["aggregation"] as? String, "average")
    }

    func testDamagedEntryDoesNotDiscardOtherSavedPresetsOrOverwriteSource() throws {
        let first = CustomCoolingPreset(name: "A", curve: BuiltInCoolingPreset.quiet.factoryCurve)
        let second = CustomCoolingPreset(name: "B", curve: BuiltInCoolingPreset.strong.factoryCurve)
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([first, second])) as? [[String: Any]])
        var duplicate = records[0]
        duplicate["name"] = "duplicate"
        let payload: [String: Any] = [
            "version": 2,
            "presets": [records[0], ["name": "bad"], duplicate, records[1]],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        defaults.set(data, forKey: FanPreferenceKey.customPresets)
        let saved = CustomCoolingPresetStore.load(defaults: defaults)
        XCTAssertEqual(saved.map(\.id), [first.id, second.id])
        XCTAssertEqual(saved.map(\.name), ["A", "B"])
        XCTAssertEqual(saved.map(\.curve), [first.curve, second.curve])
        XCTAssertEqual(defaults.data(forKey: FanPreferenceKey.customPresets), data)
    }

    func testUnknownOrVanishedPresetNeverTakesControlAtStartup() {
        for token in ["builtin:gone", "custom:bad-id", "custom:\(UUID())", "invalid", "future:strong"] {
            defaults.set("preset:" + token, forKey: FanPreferenceKey.lastMode)
            let helper = FakeHelper()
            let controller = FanController(helper: helper, serviceManager: FakeServiceManager(), defaults: defaults)
            XCTAssertEqual(controller.mode, .automatic, token)
            XCTAssertTrue(helper.writes.isEmpty)
        }
    }

    func testServiceVersionAndMoveAreIndependentReasonsToRegister() {
        let manager = FanServiceManager(defaults: defaults)
        XCTAssertFalse(manager.needsReRegistration(runningBuild: nil))
        manager.markCurrentBundleRegistered()
        XCTAssertFalse(manager.needsReRegistration(runningBuild: FanServiceManager.currentBuild))
        XCTAssertFalse(manager.needsReRegistration(runningBuild: "unknown"))
        XCTAssertTrue(manager.needsReRegistration(runningBuild: FanServiceManager.currentBuild + "1"))
        defaults.set("/old/Fanito.app", forKey: "fan.service.registeredPath")
        XCTAssertTrue(manager.needsReRegistration(runningBuild: FanServiceManager.currentBuild))
        XCTAssertTrue(manager.needsReRegistration(runningBuild: "unknown"))
    }

    func testInterruptedServiceUsesRegistrationHistoryOnlyWhenBuildIsMissing() {
        let manager = FanServiceManager(defaults: defaults)
        defaults.set(Bundle.main.bundlePath, forKey: "fan.service.registeredPath")
        XCTAssertTrue(manager.needsReRegistration(runningBuild: nil), "旧版只记录了路径")
        XCTAssertFalse(manager.needsReRegistration(runningBuild: FanServiceManager.currentBuild))
        manager.markCurrentBundleRegistered()
        XCTAssertFalse(manager.needsReRegistration(runningBuild: nil))
        defaults.set("previous", forKey: "fan.service.registeredBuild")
        XCTAssertTrue(manager.needsReRegistration(runningBuild: nil))
        XCTAssertFalse(manager.needsReRegistration(runningBuild: FanServiceManager.currentBuild))
    }

    func testInstalledUpgradeClearsOldUpdateHintAndUsesNumericVersionOrdering() {
        XCTAssertEqual(UpdateController.pendingVersion("1.10.0", installed: "1.9.5"), "1.10.0")
        XCTAssertNil(UpdateController.pendingVersion("1.10.0", installed: "1.10.0"))
        XCTAssertNil(UpdateController.pendingVersion("1.9.5", installed: "1.10.0"))
        XCTAssertNil(UpdateController.pendingVersion(nil, installed: "1.10.0"))
    }
}
