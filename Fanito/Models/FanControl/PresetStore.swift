import Foundation
import os

struct PresetStore {
    private let defaults: UserDefaults
    private var builtIns: [BuiltInCoolingPreset: FanCurveProfile]
    private(set) var customPresets: [CustomCoolingPreset]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        builtIns = PresetArchive.loadBuiltIns(defaults: defaults)
        customPresets = CustomCoolingPresetStore.load(defaults: defaults)
    }

    func curve(for id: CoolingPresetID) -> FanCurveProfile? {
        switch id {
        case .builtIn(let preset): builtIns[preset] ?? preset.factoryCurve
        case .custom(let uuid): customPresets.first { $0.id == uuid }?.curve
        }
    }

    mutating func createPreset() -> CoolingPresetID? {
        guard customPresets.count < CustomPresetRules.maximumCount else { return nil }
        let name = CustomPresetRules.defaultName(takenNames: CustomPresetRules.reservedNames)
        let preset = CustomCoolingPreset(name: name, curve: BuiltInCoolingPreset.balanced.factoryCurve)
        customPresets.append(preset)
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        return .custom(preset.id)
    }

    mutating func deletePreset(_ id: CoolingPresetID) {
        guard case .custom(let uuid) = id,
              let index = customPresets.firstIndex(where: { $0.id == uuid }) else { return }
        customPresets.remove(at: index)
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
    }

    mutating func renamePreset(_ id: CoolingPresetID, to name: String) -> CustomPresetRules.NameProblem? {
        guard case .custom(let uuid) = id,
              let index = customPresets.firstIndex(where: { $0.id == uuid }) else { return .empty }
        let taken = CustomPresetRules.reservedNames + customPresets.filter { $0.id != uuid }.map(\.name)
        if let problem = CustomPresetRules.problem(with: name, takenNames: taken) { return problem }
        customPresets[index].name = CustomPresetRules.normalized(name)
        CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        return nil
    }

    @discardableResult
    mutating func updateCurve(_ curve: FanCurveProfile, for id: CoolingPresetID) -> Bool {
        let cleaned = curve.sanitized()
        guard let original = self.curve(for: id), cleaned != original else { return false }
        switch id {
        case .builtIn(let preset):
            builtIns[preset] = cleaned
            PresetArchive.saveBuiltIns(builtIns, defaults: defaults)
        case .custom(let uuid):
            guard let index = customPresets.firstIndex(where: { $0.id == uuid }) else { return false }
            customPresets[index].curve = cleaned
            CustomCoolingPresetStore.save(customPresets, defaults: defaults)
        }
        return true
    }
}

private enum PresetArchive {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "presets")

    struct Entry<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    private struct BuiltIns: Encodable {
        let version: Int
        let curves: [String: FanCurveProfile]
    }

    private struct SavedBuiltIns: Decodable {
        let version: Int
        let curves: [String: Entry<FanCurveProfile>]
    }

    static func loadBuiltIns(defaults: UserDefaults) -> [BuiltInCoolingPreset: FanCurveProfile] {
        guard let data = data(for: FanPreferenceKey.builtInCurves, defaults: defaults),
              let archive = try? JSONDecoder().decode(SavedBuiltIns.self, from: data),
              archive.version == 2 else { return [:] }
        var curves: [BuiltInCoolingPreset: FanCurveProfile] = [:]
        for (raw, entry) in archive.curves {
            guard let preset = BuiltInCoolingPreset(rawValue: raw), let curve = entry.value else { continue }
            curves[preset] = curve.sanitized()
        }
        return curves
    }

    // 只给旧记录补字段。先过滤再保存会把无法解码的同级记录永久抹掉。
    static func data(for key: String, defaults: UserDefaults) -> Data? {
        guard let data = defaults.data(forKey: key),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if key == FanPreferenceKey.customPresets {
            guard json["version"] as? Int == 1, let items = json["presets"] as? [Any] else { return data }
            json["version"] = 2
            json["presets"] = items.map { item -> Any in
                guard var record = item as? [String: Any], var curve = record["curve"] as? [String: Any] else {
                    return item
                }
                curve["aggregation"] = FanAggregation.average.rawValue
                record["curve"] = curve
                return record
            }
        } else {
            guard json["version"] == nil else { return data }
            for preset in BuiltInCoolingPreset.allCases {
                guard var curve = json[preset.rawValue] as? [String: Any] else { continue }
                curve["aggregation"] = FanAggregation.average.rawValue
                json[preset.rawValue] = curve
                if let raw = try? JSONSerialization.data(withJSONObject: curve),
                   let profile = try? JSONDecoder().decode(FanCurveProfile.self, from: raw),
                   wasFactory(profile, for: preset) {
                    json.removeValue(forKey: preset.rawValue)
                }
            }
            json = ["version": 2, "curves": json]
        }
        do {
            let migrated = try JSONSerialization.data(withJSONObject: json)
            defaults.set(migrated, forKey: key)
            return migrated
        } catch {
            log.error("Preset migration failed for \(key, privacy: .public): \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    // 旧版点过恢复出厂也会留一条记录。曲线形状没改过的跟随新出厂值。
    private static func wasFactory(_ curve: FanCurveProfile, for preset: BuiltInCoolingPreset) -> Bool {
        guard curve.sensor == .maxChip else { return false }
        let temperatures: [Double] = switch preset {
        case .quiet: [40, 60, 75, 90]
        case .balanced: [40, 55, 70, 85, 95]
        case .strong: [35, 50, 65, 78]
        }
        return curve.points.map(\.celsius) == temperatures
            && curve.points.map(\.percent) == preset.factoryCurve.points.map(\.percent)
    }

    static func saveBuiltIns(_ curves: [BuiltInCoolingPreset: FanCurveProfile], defaults: UserDefaults) {
        let raw = Dictionary(uniqueKeysWithValues: curves.map { ($0.key.rawValue, $0.value) })
        save(BuiltIns(version: 2, curves: raw), key: FanPreferenceKey.builtInCurves, defaults: defaults)
    }

    static func save(_ payload: some Encodable, key: String, defaults: UserDefaults) {
        do {
            defaults.set(try JSONEncoder().encode(payload), forKey: key)
        } catch {
            log.error("Preset encoding failed for \(key, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }
}

enum CustomCoolingPresetStore {
    private struct Payload: Encodable {
        let version: Int
        let presets: [CustomCoolingPreset]
    }

    private struct SavedPresets: Decodable {
        let version: Int
        let presets: [PresetArchive.Entry<CustomCoolingPreset>]
    }

    static func load(defaults: UserDefaults) -> [CustomCoolingPreset] {
        guard let data = PresetArchive.data(for: FanPreferenceKey.customPresets, defaults: defaults),
              let payload = try? JSONDecoder().decode(SavedPresets.self, from: data),
              payload.version == 2 else { return [] }
        var seen = Set<UUID>()
        var result: [CustomCoolingPreset] = []
        for var preset in payload.presets.compactMap(\.value) where !seen.contains(preset.id) {
            let name = String(CustomPresetRules.normalized(preset.name).prefix(CustomPresetRules.maximumNameLength))
            guard !name.isEmpty else { continue }
            seen.insert(preset.id)
            preset.name = name
            preset.curve = preset.curve.sanitized()
            result.append(preset)
        }
        return result
    }

    static func save(_ presets: [CustomCoolingPreset], defaults: UserDefaults) {
        PresetArchive.save(Payload(version: 2, presets: presets), key: FanPreferenceKey.customPresets, defaults: defaults)
    }
}
