import Foundation

/// 内置的三个冷却预设。
enum BuiltInCoolingPreset: String, CaseIterable, Identifiable, Sendable {
    case quiet
    case balanced
    case strong

    var id: String { rawValue }

    var title: String { FanitoLocalization.string(titleKey) }

    var titleKey: String {
        switch self {
        case .quiet: "Quiet"
        case .balanced: "Balanced"
        case .strong: "Strong Cooling"
        }
    }

    /// 出厂曲线（可编辑，改动按预设单独保存）。
    /// 控制点的 ID 按「预设 + 序号」确定，每次读到的都一样，
    /// 图表选中的点和提交编辑时的点才对得上。
    var factoryCurve: FanCurveProfile {
        switch self {
        case .quiet: Self.quietCurve
        case .balanced: Self.balancedCurve
        case .strong: Self.strongCurve
        }
    }

    private static let quietCurve = makeCurve(0, [(40, 0), (65, 15), (80, 35), (90, 60)])
    private static let balancedCurve = makeCurve(1, [(40, 0), (60, 18), (75, 45), (90, 85), (95, 85)])
    private static let strongCurve = makeCurve(2, [(35, 10), (55, 35), (70, 70), (78, 100)])

    private static func makeCurve(_ ordinal: Int, _ table: [(celsius: Double, percent: Double)]) -> FanCurveProfile {
        FanCurveProfile(
            sensor: .maxChip,
            points: table.enumerated().map { index, point in
                FanCurvePoint(
                    id: Self.stablePointID(presetOrdinal: ordinal, index: index),
                    celsius: point.celsius,
                    percent: point.percent
                )
            }
        )
    }

    static func stablePointID(presetOrdinal: Int, index: Int) -> UUID {
        UUID(uuidString: String(format: "F4A00000-%04X-4000-8000-%012X", presetOrdinal, index)) ?? UUID()
    }
}

/// 任意预设的稳定标识：内置或自定义。
enum CoolingPresetID: Hashable, Identifiable, Sendable {
    case builtIn(BuiltInCoolingPreset)
    case custom(UUID)

    static let fallback = CoolingPresetID.builtIn(.balanced)

    var id: String { token }

    /// 持久化形式：`builtin:balanced` 或 `custom:<uuid>`。
    var token: String {
        switch self {
        case .builtIn(let preset): "builtin:\(preset.rawValue)"
        case .custom(let id): "custom:\(id.uuidString)"
        }
    }

    init?(token: String) {
        let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "builtin":
            guard let preset = BuiltInCoolingPreset(rawValue: parts[1]) else { return nil }
            self = .builtIn(preset)
        case "custom":
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .custom(id)
        default:
            return nil
        }
    }

    var builtInPreset: BuiltInCoolingPreset? {
        if case .builtIn(let preset) = self { return preset }
        return nil
    }

    var isBuiltIn: Bool { builtInPreset != nil }
}

/// 用户自己建的预设：名字和独立的曲线。
struct CustomCoolingPreset: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var curve: FanCurveProfile
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        curve: FanCurveProfile,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.curve = curve.sanitized()
        self.createdAt = createdAt
    }
}

/// 给界面用的预设条目，内置和自定义统一。
struct FanPreset: Identifiable, Equatable {
    let id: CoolingPresetID
    let title: String
    let curve: FanCurveProfile
    var isBuiltIn: Bool { id.isBuiltIn }

    /// 旧预设与模式同名时只在面板中区分，重命名框仍显示原名。
    var modeTitle: String {
        guard !isBuiltIn, CustomPresetRules.reservedNames.contains(where: { $0.lowercased() == title.lowercased() })
        else { return title }
        return FanitoLocalization.format("Custom · %@", title)
    }
    /// 是否正在运行（当前模式就是它）。
    let isRunning: Bool
}

/// 自定义预设的数量与命名规则。
enum CustomPresetRules {
    /// 只能新建 1 个，面板一排放得下；1.2.0 时建的多个照样保留
    static let maximumCount = 1
    static let maximumNameLength = 16
    static let reservedNames = AppLanguage.allCases.flatMap { language in
        (["Auto", "Manual"] + BuiltInCoolingPreset.allCases.map(\.titleKey)).map {
            FanitoLocalization.string($0, language: language)
        }
    }

    enum NameProblem: Equatable {
        case empty
        case tooLong
        case duplicate(String)

        var message: String {
            switch self {
            case .empty:
                FanitoLocalization.string("Enter a name")
            case .tooLong:
                FanitoLocalization.format("Names can be up to %d characters", CustomPresetRules.maximumNameLength)
            case .duplicate(let name):
                FanitoLocalization.format("A preset named “%@” already exists", name)
            }
        }
    }

    static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `takenNames` 是其他所有预设（含内置）的显示名。
    static func problem(with name: String, takenNames: [String]) -> NameProblem? {
        let trimmed = normalized(name)
        if trimmed.isEmpty { return .empty }
        if trimmed.count > maximumNameLength { return .tooLong }
        let lowered = trimmed.lowercased()
        if takenNames.contains(where: { $0.lowercased() == lowered }) {
            return .duplicate(trimmed)
        }
        return nil
    }

    /// 第一个没被占用的「自定义 N」。
    static func defaultName(takenNames: [String]) -> String {
        let taken = Set(takenNames.map { $0.lowercased() })
        var number = 1
        while true {
            let candidate = FanitoLocalization.format("Custom %d", number)
            if !taken.contains(candidate.lowercased()) { return candidate }
            number += 1
        }
    }
}
