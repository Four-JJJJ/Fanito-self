import Foundation

enum PreferenceKey {
    static let appLanguage = FanitoLocalization.preferenceKey
    static let appearance = "appearance"
    static let fontFamily = "fontFamily"
    static let menuBarValue = "menuBarValue"
    static let menuBarStyle = "menuBarStyle"
    static let menuBarFanValue = "menuBarFanValue"
    static let showDockIcon = "showDockIcon"
    static let launchAtLogin = "launchAtLogin"
    static let samplingInterval = "samplingInterval"
    static let cpuAlertThreshold = "cpuAlertThreshold"
    static let memoryAlertThreshold = "memoryAlertThreshold"
    static let diskAlertThreshold = "diskAlertThreshold"
    static let temperatureAlertThreshold = "temperatureAlertThreshold"
    static let notificationAlerts = "notificationAlerts"
    static let alertSounds = "alertSounds"
    static let repeatAlerts = "repeatAlerts"
    static let panelBlockOrder = "panelBlockOrder"
    /// Sparkle 检查到的新版本号，面板标题栏显示「有新版本」用
    static let availableUpdateVersion = "availableUpdateVersion"

    static let showCPU = "showCPU"
    static let showMemory = "showMemory"
    static let showGPU = "showGPU"
    static let showNetwork = "showNetwork"
    static let showStorage = "showStorage"
    static let showPower = "showPower"
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String { FanitoLocalization.string(rawValue.capitalized) }
}

/// 菜单栏风扇图标后面跟的数值：三选一
enum MenuBarValue: String, CaseIterable, Identifiable {
    case fanSpeed, power, temperature

    var id: String { rawValue }

    func title(language: AppLanguage) -> String {
        let key: String = switch self {
        case .fanSpeed: "Fan speed"
        case .power: "Power draw"
        case .temperature: "Temperature"
        }
        return FanitoLocalization.string(key, language: language)
    }
}

enum MenuBarDisplayStyle: String, CaseIterable {
    case iconValue, graphValue, value

    var showsIcon: Bool { self == .iconValue }
    var showsGraph: Bool { self == .graphValue }

    func title(language: AppLanguage) -> String {
        let key: String = switch self {
        case .iconValue: "Icon + value"
        case .graphValue: "Graph + value"
        case .value: "Value only"
        }
        return FanitoLocalization.string(key, language: language)
    }
}

/// 显示转速时取哪台风扇的
enum MenuBarFanValue: String, CaseIterable {
    case fastest, average, slowest

    func title(language: AppLanguage) -> String {
        let key: String = switch self {
        case .fastest: "Faster fan speed"
        case .average: "Average fan speed"
        case .slowest: "Slower fan speed"
        }
        return FanitoLocalization.string(key, language: language)
    }

    func rpm(_ values: [Double]) -> Double? {
        switch self {
        case .fastest: values.max()
        case .average: values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        case .slowest: values.min()
        }
    }

    /// 直接从风扇数组计算目标转速，避免每次采样额外分配 `[Double]`
    func rpm(of fans: [FanUsage]) -> Double? {
        guard let first = fans.first?.revolutionsPerMinute else { return nil }
        switch self {
        case .fastest:
            var best = first
            for fan in fans.dropFirst() where fan.revolutionsPerMinute > best {
                best = fan.revolutionsPerMinute
            }
            return best
        case .average:
            var sum = first
            for fan in fans.dropFirst() { sum += fan.revolutionsPerMinute }
            return sum / Double(fans.count)
        case .slowest:
            var best = first
            for fan in fans.dropFirst() where fan.revolutionsPerMinute < best {
                best = fan.revolutionsPerMinute
            }
            return best
        }
    }
}
