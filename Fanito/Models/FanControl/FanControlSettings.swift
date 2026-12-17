import Foundation

/// 风扇控制的偏好键，统一 `fan.` 前缀。
enum FanPreferenceKey {
    /// 上次的模式：`automatic`、`manual` 或 `preset:<预设标识>`。
    static let lastMode = "fan.lastMode"
    /// 带版本号的内置曲线字典，键为预设 rawValue。
    static let builtInCurves = "fan.builtInCurves"
    static let customPresets = "fan.customPresets"
    static let manualPercent = "fan.manualPercent"
    static let syncManualFans = "fan.syncManualFans"
    /// 不同步时每个风扇各自的百分比（风扇序号字符串 → 百分比）。
    static let manualFanPercents = "fan.manualFanPercents"
    static let automaticRestoreDuration = "fan.automaticRestoreDuration"
    static let launchBehavior = "fan.launchBehavior"
}

/// 手动或预设模式保持多久后自动交还 macOS。
enum AutomaticRestoreDuration: Int, CaseIterable, Identifiable, Sendable {
    case fifteenMinutes = 900
    case thirtyMinutes = 1_800
    case oneHour = 3_600
    case never = 0

    var id: Int { rawValue }

    /// 秒数；`never` 为 nil。
    var seconds: TimeInterval? {
        self == .never ? nil : TimeInterval(rawValue)
    }

    var title: String {
        switch self {
        case .fifteenMinutes: FanitoLocalization.string("15 minutes")
        case .thirtyMinutes: FanitoLocalization.string("30 minutes")
        case .oneHour: FanitoLocalization.string("1 hour")
        case .never: FanitoLocalization.string("Never")
        }
    }
}

/// 启动 Fanito 时风扇怎么处理。
enum FanLaunchBehavior: String, CaseIterable, Identifiable, Sendable {
    case restoreLastMode
    case handBackToSystem

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restoreLastMode: FanitoLocalization.string("Restore the last mode")
        case .handBackToSystem: FanitoLocalization.string("Hand back to macOS")
        }
    }
}
