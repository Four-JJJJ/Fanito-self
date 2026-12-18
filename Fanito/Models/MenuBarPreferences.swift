import Foundation

enum MenuBarValue: String, CaseIterable {
    case fanSpeed, temperature, power, cpu, gpu, memory, network, storage, disk

    var symbol: String {
        switch self {
        case .fanSpeed: "FanBlades"
        case .temperature: "thermometer.medium"
        case .power: "bolt.fill"
        case .cpu: SystemBlockID.cpu.symbol
        case .gpu: SystemBlockID.gpu.symbol
        case .memory: SystemBlockID.memory.symbol
        case .network: "network"
        case .storage: SystemBlockID.storage.symbol
        case .disk: "MenuDiskActivity"
        }
    }

    func title(language: AppLanguage) -> String {
        let key: String = switch self {
        case .fanSpeed: "Fan speed"
        case .temperature: "Temperature"
        case .power: "System power"
        case .cpu: "CPU usage"
        case .gpu: "GPU usage"
        case .memory: "Memory"
        case .network: "Network speed"
        case .storage: "Storage space"
        case .disk: "Disk activity"
        }
        return FanitoLocalization.string(key, language: language)
    }

    var styles: [MenuBarDisplayStyle] {
        switch self {
        case .network: [.both, .stacked, .incoming, .outgoing]
        case .disk: [.both, .incoming, .outgoing]
        default: [.iconValue, .graphValue, .value]
        }
    }

    var visibilityKey: String { "menuBar.\(rawValue).visible" }
    var styleKey: String { "menuBar.\(rawValue).style" }
    var capacityKey: String { "menuBar.\(rawValue).capacity" }
}

enum MenuBarDisplayStyle: String {
    case iconValue, graphValue, value, both, stacked, incoming, outgoing

    func title(for metric: MenuBarValue) -> String {
        let key: String = switch self {
        case .iconValue: "Icon + value"
        case .graphValue where metric == .storage: "Ring + value"
        case .graphValue where metric == .memory: "Bar + value"
        case .graphValue: "Graph + value"
        case .value: "Value only"
        case .both: metric == .network ? "Download and upload" : "Read and write"
        case .stacked: "Stacked rates"
        case .incoming: metric == .network ? "Download only" : "Read only"
        case .outgoing: metric == .network ? "Upload only" : "Write only"
        }
        return FanitoLocalization.string(key)
    }
}

enum MenuBarCapacity: String, CaseIterable {
    case used, available, percent

    func title(for metric: MenuBarValue) -> String {
        let key: String = switch self {
        case .used: metric == .memory ? "Used memory" : "Used space"
        case .available: metric == .memory ? "Available memory" : "Available space"
        case .percent: "Percent used"
        }
        return FanitoLocalization.string(key)
    }
}

struct MenuBarPreferences: Equatable {
    private(set) var order: [MenuBarValue]
    private(set) var enabled: Set<MenuBarValue> = []
    private var styles: [MenuBarValue: MenuBarDisplayStyle] = [:]
    let fan: MenuBarFanValue
    let memory: MenuBarCapacity
    let storage: MenuBarCapacity

    init(_ defaults: UserDefaults = .standard) {
        let saved = defaults.stringArray(forKey: PreferenceKey.menuBarOrder) ?? []
        var seen = Set<MenuBarValue>()
        order = (saved.compactMap(MenuBarValue.init(rawValue:)) + MenuBarValue.allCases)
            .filter { seen.insert($0).inserted }
        fan = defaults.string(forKey: PreferenceKey.menuBarFanValue).flatMap(MenuBarFanValue.init) ?? .fastest
        memory = defaults.string(forKey: MenuBarValue.memory.capacityKey).flatMap(MenuBarCapacity.init) ?? .used
        storage = defaults.string(forKey: MenuBarValue.storage.capacityKey).flatMap(MenuBarCapacity.init) ?? .available
        // 升级时只给原来选中的指标继承样式，显式关闭后不能再被旧值打开。
        let previous = defaults.string(forKey: PreferenceKey.menuBarValue).flatMap(MenuBarValue.init) ?? .temperature
        let oldStyle = defaults.string(forKey: PreferenceKey.menuBarStyle)
        for metric in order {
            if defaults.object(forKey: metric.visibilityKey) as? Bool ?? (previous == metric) {
                enabled.insert(metric)
            }
            let raw = defaults.string(forKey: metric.styleKey) ?? (metric == previous ? oldStyle : nil)
            if let style = raw.flatMap(MenuBarDisplayStyle.init), metric.styles.contains(style) {
                styles[metric] = style
            }
        }
        // 旧配置没有开启时间，分组时保留各组已有的相对顺序。
        order = visible + order.filter { !enabled.contains($0) }
    }

    var visible: [MenuBarValue] { order.filter(enabled.contains) }

    /// 启动时写下默认指标：动过菜单栏设置的沿用当时的风扇转速，全新安装默认温度。
    /// 必须先落盘，否则新用户一开别的指标就会被当成改过设置，默认跳回风扇转速。
    static func pinDefaultMetric(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: PreferenceKey.menuBarValue) == nil else { return }
        let keys = [PreferenceKey.menuBarStyle, PreferenceKey.menuBarFanValue, PreferenceKey.menuBarOrder]
            + MenuBarValue.allCases.flatMap { [$0.visibilityKey, $0.styleKey, $0.capacityKey] }
        let customized = keys.contains { defaults.object(forKey: $0) != nil }
        defaults.set((customized ? MenuBarValue.fanSpeed : .temperature).rawValue, forKey: PreferenceKey.menuBarValue)
    }

    func style(for metric: MenuBarValue) -> MenuBarDisplayStyle {
        styles[metric] ?? metric.styles[0]
    }

    var showsFan: Bool {
        enabled.isEmpty || (enabled.contains(.fanSpeed) && style(for: .fanSpeed) == .iconValue)
            || (!enabled.contains(.fanSpeed) && enabled.contains(.temperature) && style(for: .temperature) == .iconValue)
    }

    func setEnabled(_ isOn: Bool, for metric: MenuBarValue, defaults: UserDefaults) {
        guard isOn != enabled.contains(metric) else { return }
        if isOn {
            // 先排到现有读数末尾，避免刚开启的指标按枚举顺序插进前面。
            var next = order.filter { $0 != metric }
            next.insert(metric, at: enabled.count)
            defaults.set(next.map(\.rawValue), forKey: PreferenceKey.menuBarOrder)
        }
        defaults.set(isOn, forKey: metric.visibilityKey)
    }

    func move(_ metric: MenuBarValue, to target: MenuBarValue, defaults: UserDefaults) {
        guard let from = order.firstIndex(of: metric), let to = order.firstIndex(of: target), from != to else { return }
        var next = order
        next.insert(next.remove(at: from), at: to)
        defaults.set(next.map(\.rawValue), forKey: PreferenceKey.menuBarOrder)
    }
}
