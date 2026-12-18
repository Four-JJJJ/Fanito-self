import Foundation

nonisolated enum MemoryPressureLevel: String, Sendable {
    case normal
    case warning
    case critical
    case unavailable
}

nonisolated struct CPUUsage: Sendable {
    var isAvailable = true
    var total: Double = 0
    var user: Double = 0
    var system: Double = 0
    var nice: Double = 0
    var idle: Double = 100
    var perCore: [Double] = []

    nonisolated init(
        total: Double = 0,
        user: Double = 0,
        system: Double = 0,
        nice: Double = 0,
        idle: Double = 100,
        perCore: [Double] = [],
        isAvailable: Bool = true
    ) {
        self.isAvailable = isAvailable
        self.total = total
        self.user = user
        self.system = system
        self.nice = nice
        self.idle = idle
        self.perCore = perCore
    }
}

nonisolated struct MemoryUsage: Sendable {
    var totalBytes: UInt64 = 0
    var usedBytes: UInt64 = 0
    var freeBytes: UInt64 = 0
    var cachedBytes: UInt64 = 0
    var wiredBytes: UInt64 = 0
    var compressedBytes: UInt64 = 0
    var swapUsedBytes: UInt64 = 0
    var pageIns: UInt64 = 0
    var pageOuts: UInt64 = 0
    var faults: UInt64 = 0
    var pressure: MemoryPressureLevel = .unavailable

    nonisolated init(
        totalBytes: UInt64 = 0,
        usedBytes: UInt64 = 0,
        freeBytes: UInt64 = 0,
        cachedBytes: UInt64 = 0,
        wiredBytes: UInt64 = 0,
        compressedBytes: UInt64 = 0,
        swapUsedBytes: UInt64 = 0,
        pageIns: UInt64 = 0,
        pageOuts: UInt64 = 0,
        faults: UInt64 = 0,
        pressure: MemoryPressureLevel = .unavailable
    ) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.freeBytes = freeBytes
        self.cachedBytes = cachedBytes
        self.wiredBytes = wiredBytes
        self.compressedBytes = compressedBytes
        self.swapUsedBytes = swapUsedBytes
        self.pageIns = pageIns
        self.pageOuts = pageOuts
        self.faults = faults
        self.pressure = pressure
    }

    var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(usedBytes) / Double(totalBytes) * 100
    }
}

struct NetworkInterfaceUsage: Identifiable, Sendable {
    let name: String
    let kind: String
    let address: String?
    let receivedBytes: UInt64
    let sentBytes: UInt64
    let isActive: Bool
    let linkSpeedBitsPerSecond: UInt64

    var id: String { name }
}

struct WiFiUsage: Sendable {
    let interfaceName: String
    let physicalMode: String
    let networkName: String?
    let signalStrengthDBm: Int?
    let channelDescription: String?
    let transmitRateBitsPerSecond: UInt64
}

struct NetworkProxyUsage: Sendable {
    let type: String
    let host: String
    let isTunnel: Bool
}

nonisolated struct NetworkUsage: Sendable {
    var isAvailable = false
    var downloadBytesPerSecond: Double = 0
    var uploadBytesPerSecond: Double = 0
    var totalReceivedBytes: UInt64 = 0
    var totalSentBytes: UInt64 = 0
    var primaryInterfaceName: String?
    var gateway: String?
    var proxy: NetworkProxyUsage?
    var wifi: WiFiUsage?
    var interfaces: [NetworkInterfaceUsage] = []

    nonisolated init(
        downloadBytesPerSecond: Double = 0,
        uploadBytesPerSecond: Double = 0,
        totalReceivedBytes: UInt64 = 0,
        totalSentBytes: UInt64 = 0,
        primaryInterfaceName: String? = nil,
        gateway: String? = nil,
        proxy: NetworkProxyUsage? = nil,
        wifi: WiFiUsage? = nil,
        interfaces: [NetworkInterfaceUsage] = [],
        isAvailable: Bool = false
    ) {
        self.isAvailable = isAvailable
        self.downloadBytesPerSecond = downloadBytesPerSecond
        self.uploadBytesPerSecond = uploadBytesPerSecond
        self.totalReceivedBytes = totalReceivedBytes
        self.totalSentBytes = totalSentBytes
        self.primaryInterfaceName = primaryInterfaceName
        self.gateway = gateway
        self.proxy = proxy
        self.wifi = wifi
        self.interfaces = interfaces
    }
}

nonisolated struct VolumeUsage: Identifiable, Sendable {
    let mountPath: String
    let format: String?
    let totalBytes: Int64
    let availableBytes: Int64

    var id: String { mountPath }
    var usedBytes: Int64 { max(0, totalBytes - availableBytes) }
    var usedPercent: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(usedBytes) / Double(totalBytes) * 100
    }
}

nonisolated struct DiskActivity: Sendable {
    var hasReadRate = false
    var hasWriteRate = false
    var readBytesPerSecond: Double = 0
    var writeBytesPerSecond: Double = 0
    var readOperationsPerSecond: Double = 0
    var writeOperationsPerSecond: Double = 0

    nonisolated init(
        readBytesPerSecond: Double = 0,
        writeBytesPerSecond: Double = 0,
        readOperationsPerSecond: Double = 0,
        writeOperationsPerSecond: Double = 0
    ) {
        self.readBytesPerSecond = readBytesPerSecond
        self.writeBytesPerSecond = writeBytesPerSecond
        self.readOperationsPerSecond = readOperationsPerSecond
        self.writeOperationsPerSecond = writeOperationsPerSecond
    }
}

nonisolated struct DriveHealth: Sendable {
    var model: String?
    var smartStatus: String?
    var trimEnabled: Bool?
    var temperatureCelsius: Double?
    var totalWrittenBytes: UInt64?
    /// 最近一次读取 SMART 失败，`temperatureCelsius` 是旧值：监控可以照常显示并标过期，风扇曲线不能用。
    var temperatureIsStale = false
    /// 温度读数的来源："NVMe SMART (internal)"、"NVMe SMART (external)"、"HID NAND"、"SMC TH keys"；读不到为 nil
    var temperatureSource: String?

    nonisolated init(
        model: String? = nil,
        smartStatus: String? = nil,
        trimEnabled: Bool? = nil,
        temperatureCelsius: Double? = nil,
        totalWrittenBytes: UInt64? = nil,
        temperatureIsStale: Bool = false,
        temperatureSource: String? = nil
    ) {
        self.temperatureIsStale = temperatureIsStale
        self.temperatureSource = temperatureSource
        self.model = model
        self.smartStatus = smartStatus
        self.trimEnabled = trimEnabled
        self.temperatureCelsius = temperatureCelsius
        self.totalWrittenBytes = totalWrittenBytes
    }
}

nonisolated struct TemperatureSensor: Identifiable, Sendable {
    let name: String
    let valueCelsius: Double

    var id: String { name }
}

nonisolated struct FanUsage: Identifiable, Sendable {
    let index: Int
    let name: String
    let revolutionsPerMinute: Double
    /// 硬件最低转速（F%dMn），读不到为 nil。
    let minimumRPM: Double?
    /// 硬件最高转速（F%dMx），读不到为 nil。
    let maximumRPM: Double?
    /// 当前目标转速（F%dTg），读不到为 nil。
    let targetRPM: Double?
    /// 是否处于手动模式（模式键为 1），读不到为 nil。
    let isManual: Bool?

    var id: Int { index }

    nonisolated init(
        index: Int,
        name: String,
        revolutionsPerMinute: Double,
        minimumRPM: Double? = nil,
        maximumRPM: Double? = nil,
        targetRPM: Double? = nil,
        isManual: Bool? = nil
    ) {
        self.index = index
        self.name = name
        self.revolutionsPerMinute = revolutionsPerMinute
        self.minimumRPM = minimumRPM
        self.maximumRPM = maximumRPM
        self.targetRPM = targetRPM
        self.isManual = isManual
    }
}

nonisolated struct PowerUsage: Sendable {
    var batteryPercent: Double?
    var isCharging = false
    var isExternalPowerConnected = false
    var timeRemainingMinutes: Int?
    var batteryTemperatureCelsius: Double?
    var cycleCount: Int?
    var batteryHealth: String?
    var batteryHealthPercent: Double?
    var voltageVolts: Double?
    var currentAmps: Double?
    /// 整机负载（电池遥测的 SystemLoad）
    var systemLoadWatts: Double?
    /// 整机负载的来源："battery telemetry" 或 "SMC PSTR"；读不到为 nil
    var systemLoadSource: String?
    /// 从电源适配器进来的功率（电池遥测的 SystemPowerIn），没插电时是 0
    var adapterInputWatts: Double?
    var cpuTemperatureCelsius: Double?
    var gpuTemperatureCelsius: Double?
    /// CPU、GPU 温度实际采用的来源，如 "HID MTR"、"SMC M5 table"、"PMU tdie"；没读到时为 nil
    var cpuTemperatureSource: String?
    var gpuTemperatureSource: String?
    /// 只含算 CPU、GPU 温度用到的传感器，不是机器上的全部传感器
    var temperatureSensors: [TemperatureSensor]
    var fans: [FanUsage]
    /// SMC 报告的风扇数（FNum）；某只风扇转速没读到时 `fans` 会比它少。
    var reportedFanCount = 0
    var reportedFanCountIsKnown = false
    var forceTestCapability: KeyCapability = .unknown
    /// Ftst（Apple 芯片上放开风扇手动控制的开关）是否置位；读不到（或这台 Mac 没有）时为 nil。
    var fanForceTestSet: Bool?
    var cpuPowerWatts: Double?
    var gpuPowerWatts: Double?
    var neuralEnginePowerWatts: Double?
    var memoryPowerWatts: Double?

    nonisolated init(
        batteryPercent: Double? = nil,
        isCharging: Bool = false,
        isExternalPowerConnected: Bool = false,
        timeRemainingMinutes: Int? = nil,
        batteryTemperatureCelsius: Double? = nil,
        cycleCount: Int? = nil,
        batteryHealth: String? = nil,
        batteryHealthPercent: Double? = nil,
        voltageVolts: Double? = nil,
        currentAmps: Double? = nil,
        systemLoadWatts: Double? = nil,
        systemLoadSource: String? = nil,
        adapterInputWatts: Double? = nil,
        cpuTemperatureCelsius: Double? = nil,
        gpuTemperatureCelsius: Double? = nil,
        cpuTemperatureSource: String? = nil,
        gpuTemperatureSource: String? = nil,
        temperatureSensors: [TemperatureSensor] = [],
        fans: [FanUsage] = [],
        cpuPowerWatts: Double? = nil,
        gpuPowerWatts: Double? = nil,
        neuralEnginePowerWatts: Double? = nil,
        memoryPowerWatts: Double? = nil
    ) {
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.isExternalPowerConnected = isExternalPowerConnected
        self.timeRemainingMinutes = timeRemainingMinutes
        self.batteryTemperatureCelsius = batteryTemperatureCelsius
        self.cycleCount = cycleCount
        self.batteryHealth = batteryHealth
        self.batteryHealthPercent = batteryHealthPercent
        self.voltageVolts = voltageVolts
        self.currentAmps = currentAmps
        self.systemLoadWatts = systemLoadWatts
        self.systemLoadSource = systemLoadSource
        self.adapterInputWatts = adapterInputWatts
        self.cpuTemperatureCelsius = cpuTemperatureCelsius
        self.gpuTemperatureCelsius = gpuTemperatureCelsius
        self.cpuTemperatureSource = cpuTemperatureSource
        self.gpuTemperatureSource = gpuTemperatureSource
        self.temperatureSensors = temperatureSensors
        self.fans = fans
        self.cpuPowerWatts = cpuPowerWatts
        self.gpuPowerWatts = gpuPowerWatts
        self.neuralEnginePowerWatts = neuralEnginePowerWatts
        self.memoryPowerWatts = memoryPowerWatts
    }

    /// 电池功率：电压 × 瞬时电流，正数是在充电，负数是电池在供电
    var batteryWatts: Double? {
        guard let voltageVolts, let currentAmps else { return nil }
        return voltageVolts * currentAmps
    }
}

struct GPUDeviceInfo: Identifiable, Sendable {
    let registryID: UInt64
    let name: String
    let vendor: String
    let coreCount: Int?
    let metalSupport: String?
    let hasUnifiedMemory: Bool
    let unifiedMemoryBytes: UInt64?
    let mainDisplayResolution: String?
    let mainDisplayDiagonalInches: Double?
    let mainDisplayRefreshRateHertz: Double?

    var id: UInt64 { registryID }
}

nonisolated struct GPUUsage: Sendable {
    var utilizationPercent: Double?
    var rendererPercent: Double?
    var tilerPercent: Double?
    var allocatedMemoryBytes: UInt64?

    nonisolated init(
        utilizationPercent: Double? = nil,
        rendererPercent: Double? = nil,
        tilerPercent: Double? = nil,
        allocatedMemoryBytes: UInt64? = nil
    ) {
        self.utilizationPercent = utilizationPercent
        self.rendererPercent = rendererPercent
        self.tilerPercent = tilerPercent
        self.allocatedMemoryBytes = allocatedMemoryBytes
    }
}

/// CPU 核心类型。M5 起设备树的 P 是超级核、M 是性能核；之前 P 是性能核
nonisolated enum CPUCoreKind: Int, Sendable, Comparable {
    case superCore, performance, efficiency

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// clusterType 是设备树 cluster-type 的首字符；generation 是 Apple M 系列代数
    static func classify(clusterType: UInt8, generation: Int?) -> CPUCoreKind? {
        switch clusterType {
        case UInt8(ascii: "E"): return .efficiency
        case UInt8(ascii: "M"): return .performance
        case UInt8(ascii: "P"): return (generation ?? 0) >= 5 ? .superCore : .performance
        default: return nil
        }
    }
}

/// 系统热压力，同 powermetrics 的 pressure level。从中度起 macOS 会限制 CPU、GPU 频率
nonisolated enum ThermalPressure: Int, Sendable, Comparable {
    case nominal, moderate, heavy, trapping, sleeping

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 各 CPU 簇最近一个采样间隔里不空闲时的平均频率（IOReport），只在面板或设置页显示实时数据时采
nonisolated struct CPUFrequency: Sendable, Equatable {
    struct Cluster: Sendable, Equatable {
        let megahertz: Double
        let maxMegahertz: Double
        /// 这段时间里不空闲的驻留量，几个簇合起来算平均时当权重；整段空闲时为 0，频率沿用上一次
        let activeResidency: Double
    }

    /// 键是 IOReport 的簇名，如 ECPU、PCPU、PCPU1，和 HostDetails.coreClusters 对应
    var clusters: [String: Cluster] = [:]

    /// 几个簇合起来的平均频率：按不空闲的驻留加权，全都空闲时取各簇上一次的平均
    func average(of names: Set<String>) -> (megahertz: Double, maxMegahertz: Double)? {
        let picked = names.compactMap { clusters[$0] }
        guard !picked.isEmpty else { return nil }
        let weight = picked.reduce(0) { $0 + $1.activeResidency }
        let megahertz = weight > 0
            ? picked.reduce(0) { $0 + $1.megahertz * $1.activeResidency } / weight
            : picked.reduce(0) { $0 + $1.megahertz } / Double(picked.count)
        return (megahertz, picked.map(\.maxMegahertz).max() ?? megahertz)
    }
}

nonisolated struct HostDetails: Sendable {
    var model = "Mac"
    var chip = "Apple Silicon"
    var operatingSystem = FanitoSystemInfo.versionDescription(language: .english)
    var kernel = "Darwin"
    var uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    var loadAverages: [Double] = [0, 0, 0]
    var processorCount = ProcessInfo.processInfo.processorCount
    /// 逻辑核编号对应的核心类型；Intel 或读不到时为空
    var coreKinds: [Int: CPUCoreKind] = [:]
    /// 逻辑核编号对应的 IOReport 簇名（如 PCPU1），用来查这颗核的频率；Intel 或读不到时为空
    var coreClusters: [Int: String] = [:]

    nonisolated init(
        model: String = "Mac",
        chip: String = "Apple Silicon",
        operatingSystem: String = FanitoSystemInfo.versionDescription(language: .english),
        kernel: String = "Darwin",
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        loadAverages: [Double] = [0, 0, 0],
        processorCount: Int = ProcessInfo.processInfo.processorCount,
        coreKinds: [Int: CPUCoreKind] = [:],
        coreClusters: [Int: String] = [:]
    ) {
        self.model = model
        self.chip = chip
        self.operatingSystem = operatingSystem
        self.kernel = kernel
        self.uptime = uptime
        self.loadAverages = loadAverages
        self.processorCount = processorCount
        self.coreKinds = coreKinds
        self.coreClusters = coreClusters
    }

    /// 某类核心所在的 IOReport 簇名
    func clusters(of kind: CPUCoreKind) -> Set<String> {
        Set(coreKinds.compactMap { $0.value == kind ? coreClusters[$0.key] : nil })
    }
}

nonisolated struct SystemSnapshot: Sendable {
    var date = Date()
    /// 采样开始的单调时间。缓存值可供显示，不能当作新的读数确认告警或延长温控期限。
    var sampledAt = ProcessInfo.processInfo.systemUptime
    var didSampleCPU = true
    var didSampleMemory = true
    var didSampleChip = true
    var didSampleSSD = true
    var didSampleVolume = true
    var host = HostDetails()
    var cpu = CPUUsage()
    var memory = MemoryUsage()
    var network = NetworkUsage()
    var diskActivity = DiskActivity()
    var driveHealth = DriveHealth()
    var volumes: [VolumeUsage] = []
    var power = PowerUsage()
    var gpuDevices: [GPUDeviceInfo] = []
    var gpu = GPUUsage()
    var thermalFrame: ThermalFrame?
    /// 读不到（如测试环境）为 nil
    var thermalPressure: ThermalPressure?
    /// 面板和设置都关着、Intel 或这台芯片的频率表对不上时为 nil
    var cpuFrequency: CPUFrequency?
}
