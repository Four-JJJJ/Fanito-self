import Darwin
import Foundation
import IOKit
import IOKit.ps
import Synchronization

actor SystemSampler {
    /// 可选底层探针（仅单元测试注入故障/恢复路径，生产路径为 nil 零额外开销）
    struct Probes: Sendable {
        var now: (@Sendable () -> Date)?
        var createDynamicStore: (@Sendable () -> AnyObject?)?
        var readPrimaryInterfaceName: (@Sendable (AnyObject) -> String?)?
        var resolveInterfaceIndex: (@Sendable (String) -> UInt32)?
        var readInterfaceBytes: (@Sendable (UInt32) -> (received: UInt64, sent: UInt64)?)?
        var matchBatteryService: (@Sendable () -> io_service_t)?
        var readBatteryTelemetry: (@Sendable (io_service_t) -> PowerUsage?)?
        var matchGPUServices: (@Sendable () -> [io_service_t]?)?
        var readGPUUtilization: (@Sendable (io_service_t) -> Double?)?

        var readKey: (@Sendable (String) -> (KeyCapability, Double?))?
        var readDrive: (@Sendable () -> (Double, Int32, UInt64)?)?
        var readVolume: (@Sendable () -> [VolumeUsage]?)?
        var budget: TimeInterval = 1
    }

    private struct FanKeyCodes {
        let actual: UInt32
        let minimum: UInt32
        let maximum: UInt32
        let target: UInt32
        let modeLower: UInt32
        let modeUpper: UInt32

        init(index: Int) {
            actual = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "A"), fourth: UInt8(ascii: "c"))
            minimum = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "M"), fourth: UInt8(ascii: "n"))
            maximum = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "M"), fourth: UInt8(ascii: "x"))
            target = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "T"), fourth: UInt8(ascii: "g"))
            modeLower = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "m"), fourth: UInt8(ascii: "d"))
            modeUpper = SMCSensorReader.fanKeyCode(index: index, third: UInt8(ascii: "M"), fourth: UInt8(ascii: "d"))
        }
    }

    private static let fanNumKey: UInt32 = 0x464e_756d // "FNum"
    private static let fanForceTestKey: UInt32 = 0x4674_7374 // "Ftst"
    private static let fanKeys: [FanKeyCodes] = (0..<8).map(FanKeyCodes.init)

    private let probes: Probes?
    private let smcReader = SMCSensorReader()
    private let metrics: Mutex<PeripheralReader>
    private let graphics: Mutex<GPUReader>
    private let systemLane = SamplingLane<PeripheralReader.Results>(label: "Fanito.system")
    private let gpuLane = SamplingLane<GPUUsage>(label: "Fanito.gpu")
    private let volumeLane = SamplingLane<[VolumeUsage]>(label: "Fanito.volume")
    private let smartLane = SamplingLane<DriveSample>(label: "Fanito.smart")
    private let discoveryLane = SamplingLane<[String]>(label: "Fanito.discovery")
    private let batteryLane = SamplingLane<Double>(label: "Fanito.health")
    private var epoch: UInt64 = 0
    private var sampleID: UInt64 = 0
    private var hostIdentity: HostDetails?
    private var discoveredKeys: [String]?
    private var lastDiscovery: TimeInterval?
    private var cachedVolumes: [VolumeUsage] = []
    private var cachedDrive: DriveSample?
    private var cachedFrame: ThermalFrame?
    private var cachedPower = PowerUsage()
    private var cachedBatteryHealthPercent: Double?
    private var reportedFanCount: Int?
    private var fanForceTestSet: Bool?
    private var forceTestCapability: KeyCapability = .unknown
    private var resetMetrics = false
    private var batteryService: io_service_t = 0
    private var batteryPackService: io_service_t = 0

    private var lastPeripheralSample: TimeInterval?
    private var lastPowerSample: TimeInterval?
    private var lastVolumeSample: TimeInterval?
    private var lastDriveRequest: SampleStamp?
    private var lastBatteryHealthSample: TimeInterval?
    private var lastLiveThermalSample: TimeInterval?

    private let peripheralInterval: TimeInterval = 5
    private let driveHealthInterval: TimeInterval = 5 * 60
    private let idlePeripheralInterval: TimeInterval = 60

    // 面板隐藏时放慢外设采样，菜单栏不需要这么频繁地更新。
    private var isPanelVisible = false

    init(probes: Probes? = nil) {
        self.probes = probes
        self.metrics = Mutex(PeripheralReader(probes: probes))
        self.graphics = Mutex(GPUReader(probes: probes))
    }

    deinit {
        if batteryService != 0 { IOObjectRelease(batteryService) }
        if batteryPackService != 0 { IOObjectRelease(batteryPackService) }
    }

    func setPanelVisible(_ isVisible: Bool) {
        isPanelVisible = isVisible
        resetMetrics = true
    }

    /// 诊断导出按需查询已挂载卷数，不在主采样循环里枚举所有卷
    nonisolated static func mountedVolumeCount() -> Int {
        FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: [.skipHiddenVolumes]
        )?.count ?? 1
    }

    private func shouldRefresh(_ previous: TimeInterval?, at uptime: TimeInterval, interval: TimeInterval) -> Bool {
        guard let previous else { return true }
        return uptime - previous >= interval
    }

    // MARK: - 磁盘与卷

    private nonisolated static func sampleRootVolume() -> [VolumeUsage]? {
        var st = statfs()
        guard statfs("/", &st) == 0 else { return nil }
        let blockSize = Int64(st.f_bsize)
        let total = Int64(st.f_blocks) * blockSize
        var available = Int64(st.f_bavail) * blockSize
        // 访达口径含可清除空间；读不到再用 statfs 的纯空闲量
        if let important = try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage {
            available = important
        }
        return [
            VolumeUsage(
                mountPath: "/",
                format: nil,
                totalBytes: total,
                availableBytes: available
            ),
        ]
    }

    nonisolated struct DiskCounters {
        // 每块盘、每个方向各留一份有效基线，读不到时保留上次的字节数和时间。
        private struct Counter {
            var previous: (bytes: UInt64, uptime: TimeInterval)?

            mutating func rate(_ bytes: UInt64?, at uptime: TimeInterval) -> Double {
                guard let bytes else { return 0 }
                defer { previous = (bytes, uptime) }
                guard let previous, bytes >= previous.bytes, uptime > previous.uptime else { return 0 }
                return Double(bytes - previous.bytes) / (uptime - previous.uptime)
            }
        }

        private var devices: [UInt64: (read: Counter, write: Counter)] = [:]

        mutating func retainDevices(in services: [UInt64: io_service_t]) {
            devices = devices.filter { services[$0.key] != nil }
        }

        mutating func sample(
            _ services: [UInt64: io_service_t], at uptime: TimeInterval,
            statistics: (io_service_t) -> [String: Any]?
        ) -> DiskActivity {
            var activity = DiskActivity()
            for (id, service) in services {
                guard let values = statistics(service) else { continue }
                var counters = devices[id] ?? (read: Counter(), write: Counter())
                let read = (values["Bytes (Read)"] as? NSNumber)?.uint64Value
                let write = (values["Bytes (Write)"] as? NSNumber)?.uint64Value
                activity.readBytesPerSecond += counters.read.rate(read, at: uptime)
                activity.writeBytesPerSecond += counters.write.rate(write, at: uptime)
                devices[id] = counters
            }
            return activity
        }
    }

    /// 只认内置电池：接 UPS 时列表第一项可能是 UPS
    nonisolated static func internalBattery(in descriptions: [[String: Any]]) -> [String: Any]? {
        descriptions.first { ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType }
    }

    private nonisolated static func readBatteryHealth() -> Double? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "-timeout", "5", "SPPowerDataType"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? batteryHealthPercent(in: data) : nil
    }

    /// IOPS 的 Max Capacity 是当前电量的分母，不能拿来当电池健康度。
    nonisolated static func batteryHealthPercent(in data: Data) -> Double? {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = report["SPPowerDataType"] as? [[String: Any]],
              let battery = sections.first(where: { $0["_name"] as? String == "spbattery_information" }),
              let health = battery["sppower_battery_health_info"] as? [String: Any],
              let text = health["sppower_battery_health_maximum_capacity"] as? String, text.hasSuffix("%"),
              let value = Double(text.dropLast().trimmingCharacters(in: .whitespaces)),
              (1...100).contains(value) else { return nil }
        return value
    }

    /// 双显卡机型的独显休眠时统计是陈旧的，跳过；两个占用键都没有就当没读到，不当 0
    nonisolated static func gpuUtilization(statistics: [String: Any]?, agcInfo: [String: Any]?) -> Double? {
        if let poweredOff = agcInfo?["poweredOffByAGC"] as? NSNumber, poweredOff.intValue != 0 { return nil }
        guard let statistics else { return nil }
        guard let value = ((statistics["Device Utilization %"] ?? statistics["GPU Activity(%)"]) as? NSNumber)?.doubleValue,
              (0...100).contains(value) else { return nil }
        return value
    }

    // MARK: - 主机信息（仅启动初始化一次）

    private static func loadHostIdentity() -> HostDetails {
        let chip = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let cores = loadCores(chip: chip)
        return HostDetails(
            model: sysctlString("hw.model") ?? "Mac",
            chip: chip,
            operatingSystem: FanitoSystemInfo.versionDescription(language: .english),
            kernel: "Darwin",
            uptime: ProcessInfo.processInfo.systemUptime,
            loadAverages: [0, 0, 0],
            processorCount: ProcessInfo.processInfo.processorCount,
            coreKinds: cores.kinds,
            coreClusters: cores.clusters
        )
    }

    /// 每个逻辑核的类型和所属簇：设备树 cpus 下每个核心有 cluster-type（E、P 或 M）、cluster-id 和 logical-cpu-id；
    /// Intel 没有这几项，返回空字典，界面就不分组、不显示频率
    private static func loadCores(chip: String) -> (kinds: [Int: CPUCoreKind], clusters: [Int: String]) {
        let generation = AppleChipSensors.generation(brand: chip)
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return ([:], [:]) }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return ([:], [:]) }
        defer { IOObjectRelease(iterator) }

        var cores: [Int: CPUCoreKind] = [:]
        var clusterCores: [(logicalID: Int, type: UInt8, clusterID: Int)] = []
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            let type = IORegistryEntryCreateCFProperty(entry, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data
            guard let first = type?.first,
                  let kind = CPUCoreKind.classify(clusterType: first, generation: generation),
                  let id = registryInteger(entry, "logical-cpu-id")
            else { continue }
            cores[id] = kind
            if let cluster = registryInteger(entry, "cluster-id") {
                clusterCores.append((id, first, cluster))
            }
        }
        return (cores, CPUFrequencyReader.clusterNames(cores: clusterCores))
    }

    /// 设备树里的整数有的是数字、有的是小端字节
    private static func registryInteger(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        if let number = value as? NSNumber { return number.intValue }
        guard let data = value as? Data, !data.isEmpty else { return nil }
        return data.prefix(8).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
    }

    nonisolated static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// 传感器读数的有效范围：范围外的值按读不到处理
nonisolated enum SensorLimits {
    /// 满载时 105～110 °C 的读数也要算进平均
    static let temperature: ClosedRange<Double> = 10...120
    /// 没有 Mac 会低于 0.5 W，高于 500 W 多半是解码错了
    static let systemWatts: ClosedRange<Double> = 0.5...500

    static func isPlausibleFanSpeed(_ rpm: Double) -> Bool {
        rpm.isFinite && rpm >= 0 && rpm < 100_000
    }

    static func plausibleSystemWatts(_ value: Double?) -> Double? {
        guard let value, value.isFinite, systemWatts.contains(value) else { return nil }
        return value
    }
}

extension SystemSampler {
    /// 热帧先交控制器。外设结果带自己的采集时间，不给缓存换发时间戳。
    func sample(
        forceSlowMetrics: Bool = false, livePower: Bool = false,
        controlOnly: Bool = false, afterWake: Bool = false, recheckVolume: Bool = false,
        demand: SamplingDemand = .all, onThermal: (@Sendable (SystemSnapshot) async -> Void)? = nil
    ) async -> SystemSnapshot {
        let now = probes?.now?() ?? Date()
        let uptime = probes?.now == nil ? ProcessInfo.processInfo.systemUptime : now.timeIntervalSinceReferenceDate
        let control = FanThermalDemand.current
        if afterWake {
            epoch &+= 1
            cachedFrame = nil
            cachedDrive = nil
            lastDriveRequest = nil
            cachedVolumes = []
            cachedPower = PowerUsage()
            reportedFanCount = nil
            forceTestCapability = .unknown
            fanForceTestSet = nil
            resetMetrics = true
        }
        sampleID &+= 1
        let stamp = SampleStamp(epoch: epoch, sampleID: sampleID, capturedAt: uptime)
        let host = hostIdentity ?? (probes == nil ? Self.loadHostIdentity() : HostDetails())
        hostIdentity = host
        let interval = isPanelVisible ? peripheralInterval : idlePeripheralInterval
        let force = forceSlowMetrics || afterWake
        let refresh = !controlOnly && (force || shouldRefresh(lastPeripheralSample, at: uptime, interval: interval))
        let thermalInterval = control.needsLiveChipTemperature || livePower
            ? FanThermalDemand.liveChipInterval - 0.1 : interval
        let readChip = demand.chip && (force || controlOnly ||
            shouldRefresh(lastLiveThermalSample, at: uptime, interval: thermalInterval))
        var frame = ThermalFrame(stamp: stamp, cpu: cachedFrame?.cpu, gpu: cachedFrame?.gpu,
                                 ssd: cachedDrive?.reading, battery: cachedFrame?.battery)
        if readChip {
            (frame.cpu, frame.gpu) = sampleTemperatures(host: host, stamp: stamp)
            frame.battery = sampleBatteryTemperature(stamp: stamp)
            lastLiveThermalSample = uptime
        }
        if probes == nil, readChip || control.needsFanControlState || isPanelVisible {
            frame.pressure = ThermalPressure(rawValue: Int(FanitoThermalPressureLevel()))
        }
        cachedFrame = frame
        let readMode = control.needsFanControlState || isPanelVisible || force || forceTestCapability == .unknown
        let fans = demand.fans ? sampleFans(readMode: readMode, refresh: refresh) : []
        var snapshot = SystemSnapshot(
            date: now, sampledAt: uptime, didSampleCPU: false, didSampleMemory: false,
            didSampleChip: readChip, didSampleSSD: false, didSampleVolume: false, host: host,
            driveHealth: cachedDrive?.health ?? DriveHealth(), volumes: cachedVolumes,
            power: powerSnapshot(frame: frame, fans: fans), thermalFrame: frame, thermalPressure: frame.pressure
        )
        await onThermal?(snapshot)
        guard !Task.isCancelled, stamp.epoch == epoch else { return snapshot }

        let driveInterval = control.needsLiveSSDTemperature ? FanThermalDemand.liveSSDInterval
            : (forceSlowMetrics ? 15 : driveHealthInterval)
        let forceDrive = afterWake || (controlOnly && forceSlowMetrics && control.needsLiveSSDTemperature)
        let readDrive = demand.ssd && (!controlOnly || control.needsLiveSSDTemperature)
            && stamp.sampleID > (lastDriveRequest?.sampleID ?? 0)
            && (forceDrive || shouldRefresh(lastDriveRequest?.capturedAt, at: uptime, interval: driveInterval))
        let readVolume = !controlOnly && demand.volume && (refresh ||
            (recheckVolume && shouldRefresh(lastVolumeSample, at: uptime, interval: peripheralInterval)))
        let readPower = !controlOnly && demand.power && (force ||
            shouldRefresh(lastPowerSample, at: uptime, interval: livePower ? FanThermalDemand.liveChipInterval - 0.1 : interval))
        if refresh { lastPeripheralSample = uptime }
        if readVolume { lastVolumeSample = uptime }
        if readDrive { lastDriveRequest = stamp }
        if readPower { lastPowerSample = uptime }

        var regular = controlOnly ? SamplingDemand.none : demand
        regular.power = readPower
        let budget = probes?.budget ?? 1
        let reset = resetMetrics
        let visible = isPanelVisible
        let requested = regular
        let needsSystem = (!controlOnly && reset) || requested.cpu || requested.memory || requested.network || requested.disk || requested.power
        if needsSystem { resetMetrics = false }
        async let system = needsSystem ? systemLane.read(budget: budget) {
            self.metrics.withLock {
                $0.read(requested, at: uptime, refresh: refresh, names: Set(host.coreClusters.values),
                        visible: visible, reset: reset)
            }
        } : nil
        async let gpu = requested.gpu ? gpuLane.read(budget: budget) {
            self.graphics.withLock { $0.sample(refresh: refresh) }
        } : nil
        async let volumes = readVolume ? volumeLane.read(budget: budget) { [probes] in
            if let read = probes?.readVolume { return read() }
            return Self.sampleRootVolume()
        } : nil
        // 控制器下一拍就会读取 SSD，不能让慢卷拖住结果或用迟到的旧设备覆盖新设备。
        if readDrive {
            let storage = await smartLane.read(budget: budget) { [probes] in
                Self.sampleDrive(host: host, stamp: stamp, probes: probes)
            }
            if !Task.isCancelled, lastDriveRequest == stamp {
                if let storage {
                    cachedDrive = storage
                } else {
                    cachedDrive?.reading.quality = .stale
                    cachedDrive?.health.temperatureIsStale = true
                }
                snapshot.didSampleSSD = true
                snapshot.driveHealth = cachedDrive?.health ?? DriveHealth(temperatureIsStale: true)
                snapshot.thermalFrame?.ssd = cachedDrive?.reading
            }
        }
        let (stats, graphics, mounts) = await (system, gpu, volumes)
        guard !Task.isCancelled, stamp.epoch == epoch else { return snapshot }
        if readVolume {
            cachedVolumes = mounts ?? []
            snapshot.didSampleVolume = true
            snapshot.volumes = cachedVolumes
        }
        if readPower {
            cachedPower = stats?.power ?? PowerUsage()
            if visible, cachedPower.batteryPercent != nil, probes == nil,
               shouldRefresh(lastBatteryHealthSample, at: uptime, interval: cachedBatteryHealthPercent == nil ? 300 : 3600) {
                lastBatteryHealthSample = uptime
                Task {
                    let value = await batteryLane.read(budget: 6) { Self.readBatteryHealth() }
                    if stamp.epoch == epoch { cachedBatteryHealthPercent = value }
                }
            }
            snapshot.power = powerSnapshot(frame: frame, fans: fans)
        }
        snapshot.didSampleCPU = requested.cpu
        snapshot.didSampleMemory = requested.memory
        snapshot.cpu = stats?.cpu ?? CPUUsage(isAvailable: false)
        snapshot.memory = stats?.memory ?? MemoryUsage()
        snapshot.network = stats?.network ?? NetworkUsage()
        snapshot.diskActivity = stats?.disk ?? DiskActivity()
        snapshot.gpu = graphics ?? GPUUsage()
        snapshot.cpuFrequency = stats?.frequency
        return snapshot
    }

    private func powerSnapshot(frame: ThermalFrame, fans: [FanUsage]) -> PowerUsage {
        var power = cachedPower
        power.cpuTemperatureCelsius = frame.cpu?.value
        power.gpuTemperatureCelsius = frame.gpu?.value
        power.cpuTemperatureSource = frame.cpu?.source
        power.gpuTemperatureSource = frame.gpu?.source
        power.temperatureSensors = (frame.cpu?.sensors ?? []) + (frame.gpu?.sensors ?? [])
        power.batteryTemperatureCelsius = frame.battery?.value ?? power.batteryTemperatureCelsius
        power.batteryHealthPercent = power.batteryPercent == nil ? nil : cachedBatteryHealthPercent
        power.reportedFanCount = reportedFanCount ?? 0
        power.reportedFanCountIsKnown = reportedFanCount != nil
        power.fanForceTestSet = fanForceTestSet
        power.forceTestCapability = forceTestCapability
        power.fans = fans
        return power
    }

    private func sampleFans(readMode: Bool, refresh: Bool) -> [FanUsage] {
        func read(_ code: UInt32) -> (capability: KeyCapability, value: Double?) {
            guard let name = SMCSensorReader.keyName(code) else { return (.unknown, nil) }
            if let probes { return probes.readKey?(name) ?? (.unknown, nil) }
            return smcReader.reading(forKeyCode: code) {
                SensorTables.current.acceptsFan(key: name, type: $0, length: $1)
            }
        }
        func rpm(_ code: UInt32) -> Double? {
            guard let value = read(code).value, SensorLimits.isPlausibleFanSpeed(value) else { return nil }
            return value
        }
        if refresh || reportedFanCount == nil || readMode {
            reportedFanCount = read(Self.fanNumKey).value.flatMap(Int.init(exactly:)).flatMap {
                (0...Self.fanKeys.count).contains($0) ? $0 : nil
            }
        }
        if readMode {
            let ftst = read(Self.fanForceTestKey)
            forceTestCapability = ftst.capability
            fanForceTestSet = ftst.value.flatMap { $0 == 0 ? false : $0 == 1 ? true : nil }
        }
        guard let count = reportedFanCount, count > 0 else { return [] }
        var mask: UInt32?
        return (0..<count).compactMap { index in
            let keys = Self.fanKeys[index]
            guard let speed = rpm(keys.actual) else { return nil }
            let name = count == 2 ? (index == 0 ? "Left fan" : "Right fan") : "Fan \(index + 1)"
            let minimum = rpm(keys.minimum)
            let maximum = rpm(keys.maximum)
            let validRange = minimum != nil && maximum != nil && minimum! < maximum!
            var manual: Bool?
            if readMode {
                let lower = read(keys.modeLower)
                let mode = lower.capability == .absent ? read(keys.modeUpper) : lower
                if mode.capability == .absent {
                    if mask == nil { mask = read(0x4653_2120).value.flatMap(UInt32.init(exactly:)) }
                    manual = mask.map { $0 & (1 << index) != 0 }
                } else if let raw = mode.value.flatMap(Int.init(exactly:)), (0...3).contains(raw) {
                    manual = raw == 1 || raw == 2
                }
            }
            return FanUsage(index: index, name: name, revolutionsPerMinute: speed,
                            minimumRPM: validRange ? minimum : nil, maximumRPM: validRange ? maximum : nil,
                            targetRPM: readMode ? rpm(keys.target) : nil, isManual: manual)
        }
    }
}

extension SystemSampler {
    private func sampleTemperatures(host: HostDetails, stamp: SampleStamp) -> (TemperatureReading?, TemperatureReading?) {
        guard probes == nil else { return (nil, nil) }
        let profile = SensorTables.current.profile(brand: host.chip, model: host.model)
        let useHID = !host.chip.hasPrefix("Intel")
        if profile == nil, useHID, discoveredKeys == nil,
           shouldRefresh(lastDiscovery, at: stamp.capturedAt, interval: 60) {
            lastDiscovery = stamp.capturedAt
            Task {
                let names = await discoveryLane.read(budget: 5) {
                    let result = SMCSensorReader().enumerateKeys(readValue: { _, _ in false }, include: { _ in true })
                    guard let result, result.isComplete else { return nil }
                    return AppleChipSensors.unknownGPUKeys(result.keys.map(\.name))
                }
                if stamp.epoch == epoch { discoveredKeys = names }
            }
        }
        return Self.resolveTemperatures(
            brand: host.chip, model: host.model, stamp: stamp,
            hidCPU: useHID && profile != nil ? FanitoHIDCPUTemperatures().map(\.doubleValue) : [],
            hidGPU: useHID && profile != nil ? FanitoHIDGPUTemperatures().map(\.doubleValue) : [],
            tdie: { useHID ? FanitoHIDTdieTemperatures().map(\.doubleValue) : [] },
            discoveredGPUKeys: { self.discoveredKeys ?? [] }
        ) { name in
            guard let code = SMCSensorReader.fourCharacterCode(name) else { return nil }
            return self.smcReader.reading(forKeyCode: code) { type, length in
                profile?.acceptsTemperature(type: type, length: length)
                    ?? SensorTables.current.acceptsTemperature(type: type, length: length)
            }.value
        }
    }

    /// 真机与夹具走同一套来源优先级，未验证的 Tg 读数只用于显示。
    nonisolated static func resolveTemperatures(
        brand: String, model: String, osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        stamp: SampleStamp, hidCPU: [Double], hidGPU: [Double], tdie: () -> [Double],
        discoveredGPUKeys: () -> [String], readSMC: (String) -> Double?
    ) -> (cpu: TemperatureReading?, gpu: TemperatureReading?) {
        func sensors(_ keys: [String], _ label: String) -> [TemperatureSensor] {
            keys.compactMap { key in
                readSMC(key).map { TemperatureSensor(name: label + " " + key, valueCelsius: $0) }
            }
        }
        func group(_ keys: [String], _ label: String, _ source: String) -> TemperatureReading? {
            TemperatureReading(source: source, sensors: sensors(keys, label), stamp: stamp)
        }
        guard let profile = SensorTables.current.profile(brand: brand, model: model, osMajor: osMajor) else {
            let keys = AppleChipSensors.unknownGPUKeys(discoveredGPUKeys())
            return AppleChipSensors.unknownReadings(tdie: tdie(), gpu: sensors(keys, "GPU"), stamp: stamp)
        }
        let intel = brand.hasPrefix("Intel")
        let source = AppleChipSensors.smcTableSource(brand: brand)
        let cpu = AppleChipSensors.resolveCPU(
            hid: intel ? nil : .group(hidCPU, source: "HID MTR", label: "CPU", stamp: stamp),
            keyTable: { intel ? nil : group(profile.cpuKeys, "CPU", source) },
            intel: {
                guard intel else { return nil }
                return group(profile.cpuKeys, "CPU", "Intel SMC core keys")
                    ?? group(profile.packageKeys, "CPU", "Intel SMC package keys")
            },
            tdie: { intel ? nil : .group(tdie(), source: "PMU tdie", label: "CPU", stamp: stamp, quality: .estimated) }
        )
        let gpu = AppleChipSensors.resolveGPU(
            hid: intel ? nil : .group(hidGPU, source: "HID MTR", label: "GPU", stamp: stamp),
            keyTable: { intel ? nil : group(profile.gpuKeys, "GPU", source) },
            intel: { intel ? group(profile.gpuKeys, "GPU", "Intel SMC GPU keys") : nil }
        )
        return (cpu, gpu)
    }

    private func sampleBatteryTemperature(stamp: SampleStamp) -> TemperatureReading? {
        guard probes == nil else { return nil }
        if batteryService == 0 {
            batteryService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        }
        guard batteryService != 0 else { return nil }
        func property(_ service: io_service_t, _ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        func reading(_ raw: Any?, _ source: String) -> TemperatureReading? {
            guard let number = raw as? NSNumber, let celsius = SensorLimits.batteryCelsius(number) else { return nil }
            return .battery(source: source, celsius: celsius, stamp: stamp)
        }
        if let direct = reading(property(batteryService, "Temperature"), "AppleSmartBattery.Temperature") {
            return direct
        }
        if batteryPackService == 0 {
            batteryPackService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
        }
        if batteryPackService != 0,
           let pack = property(batteryPackService, "BatteryData") as? [String: Any],
           let result = reading(pack["Temperature"], "AppleSmartBatteryPack.BatteryData.Temperature") {
            return result
        }
        let data = property(batteryService, "BatteryData") as? [String: Any]
        if let embedded = reading(data?["Temperature"], "AppleSmartBattery.BatteryData.Temperature") {
            return embedded
        }
        IOObjectRelease(batteryService)
        batteryService = 0
        if batteryPackService != 0 { IOObjectRelease(batteryPackService); batteryPackService = 0 }
        return nil
    }

    private struct DriveSample: Sendable {
        var health: DriveHealth
        var reading: TemperatureReading
    }

    private nonisolated static func sampleDrive(host: HostDetails, stamp: SampleStamp, probes: Probes?) -> DriveSample? {
        var temp = Double.nan
        var warning: UInt8 = 0
        var location: Int32 = 0
        var deviceID: UInt64 = 0
        if let probes {
            guard let drive = probes.readDrive?() else { return nil }
            (temp, location, deviceID) = drive
        } else if !FanitoNVMeSMARTRead(&temp, &warning, &location, &deviceID) {
            // 兜底温度不带卷的注册表身份，只能用于显示。
            let reading: TemperatureReading?
            if host.chip.hasPrefix("Intel") {
                guard let profile = SensorTables.current.profile(brand: host.chip, model: host.model) else { return nil }
                let smc = SMCSensorReader()
                let sensors = profile.ssdKeys.compactMap { name -> TemperatureSensor? in
                    guard let key = SMCSensorReader.fourCharacterCode(name),
                          let value = smc.reading(forKeyCode: key, accepting: profile.acceptsTemperature).value
                    else { return nil }
                    return TemperatureSensor(name: name, valueCelsius: value)
                }
                reading = TemperatureReading(source: "SMC TH keys", sensors: sensors, stamp: stamp, quality: .displayOnly)
            } else {
                reading = .group(FanitoHIDNANDTemperatures().map(\.doubleValue), source: "HID NAND",
                                 label: "NAND", stamp: stamp, quality: .displayOnly)
            }
            guard let reading else { return nil }
            return DriveSample(health: DriveHealth(temperatureCelsius: reading.value, temperatureSource: reading.source),
                               reading: reading)
        }
        let source = "NVMe SMART (" + (location == 1 ? "internal" : location == 2 ? "external" : "unknown") + ")"
        let quality: ReadingQuality = location == 1 && deviceID != 0 ? .measured : .displayOnly
        guard let reading = TemperatureReading.single(
            source: source, name: "NVMe", value: temp, stamp: stamp,
            quality: quality, deviceID: deviceID == 0 ? nil : deviceID
        ) else { return nil }
        let health = DriveHealth(smartStatus: warning == 0 ? "Verified" : "Warning",
                                 temperatureCelsius: temp, temperatureSource: source)
        return DriveSample(health: health, reading: reading)
    }
}

nonisolated extension SensorLimits {
    /// 电池遥测是整型百分之一摄氏度。0 和全 1 是占位，低温不套用芯片的 10°C 下限。
    static func batteryCelsius(_ value: NSNumber) -> Double? {
        guard CFGetTypeID(value) != CFBooleanGetTypeID(),
              let raw = Int(exactly: value.doubleValue), (1...10_000).contains(raw) else { return nil }
        return Double(raw) / 100
    }
}
