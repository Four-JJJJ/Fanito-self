import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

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

        init(
            now: (@Sendable () -> Date)? = nil,
            createDynamicStore: (@Sendable () -> AnyObject?)? = nil,
            readPrimaryInterfaceName: (@Sendable (AnyObject) -> String?)? = nil,
            resolveInterfaceIndex: (@Sendable (String) -> UInt32)? = nil,
            readInterfaceBytes: (@Sendable (UInt32) -> (received: UInt64, sent: UInt64)?)? = nil,
            matchBatteryService: (@Sendable () -> io_service_t)? = nil,
            readBatteryTelemetry: (@Sendable (io_service_t) -> PowerUsage?)? = nil,
            matchGPUServices: (@Sendable () -> [io_service_t]?)? = nil,
            readGPUUtilization: (@Sendable (io_service_t) -> Double?)? = nil
        ) {
            self.now = now
            self.createDynamicStore = createDynamicStore
            self.readPrimaryInterfaceName = readPrimaryInterfaceName
            self.resolveInterfaceIndex = resolveInterfaceIndex
            self.readInterfaceBytes = readInterfaceBytes
            self.matchBatteryService = matchBatteryService
            self.readBatteryTelemetry = readBatteryTelemetry
            self.matchGPUServices = matchGPUServices
            self.readGPUUtilization = readGPUUtilization
        }
    }

    private struct HostIdentity {
        let details: HostDetails
        let cpuSMCKeyCodes: [UInt32]
        let gpuSMCKeyCodes: [UInt32]
        let isIntel: Bool
    }

    private struct CPUTicks {
        var user: UInt64
        var system: UInt64
        var idle: UInt64
        var nice: UInt64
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
    private static let systemPowerKey: UInt32 = 0x5053_5452 // "PSTR"
    private static let fanKeys: [FanKeyCodes] = (0..<8).map(FanKeyCodes.init)
    private static let physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
    private static let kernelPageSize = UInt64(vm_kernel_page_size)

    private static let intelCoreKeyCodes: [UInt32] = (0..<10).compactMap {
        SMCSensorReader.fourCharacterCode("TC\($0)C")
    }
    private static let intelPackageKeyCodes: [UInt32] = [
        "TC0D", "TC0E", "TC0F", "TC0H", "TC0P", "TCAD",
    ].compactMap(SMCSensorReader.fourCharacterCode)
    private static let intelSSDKeyCodes: [UInt32] = (0..<10).flatMap { index in
        ["A", "B", "C", "P", "V"].compactMap { SMCSensorReader.fourCharacterCode("TH\(index)\($0)") }
    }
    private static let intelGPUKeyCodes: [UInt32] = [
        "TCGC", "TG0D", "TGDD", "TG0H", "TG0P",
    ].compactMap(SMCSensorReader.fourCharacterCode)

    private let probes: Probes?

    private let hostPort = mach_host_self()
    private var previousCPUTicks: [CPUTicks] = []
    private var previousNetworkBytes: (
        interfaceName: String?,
        interfaceIndex: UInt32,
        received: UInt64,
        sent: UInt64,
        uptime: TimeInterval
    )?
    private var diskCounters = DiskCounters()
    private let smcReader = SMCSensorReader()

    // 持久化复用有效系统句柄；仅缓存成功结果，首次失败会在后续刷新时重试
    private var dynamicStore: SCDynamicStore?
    private var probeDynamicStore: AnyObject?
    private var networkBuffer = [UInt8](repeating: 0, count: 4096)
    private var primaryInterfaceName: String?
    private var primaryInterfaceIndex: UInt32 = 0

    private var blockStorageServices: [UInt64: io_service_t] = [:]
    private var gpuAcceleratorServices: [io_service_t] = []
    private var batteryService: io_service_t = 0
    private var batteryPackService: io_service_t = 0
    private var batteryUsesPackTemperature = false

    private var hostIdentity: HostIdentity?
    private var cachedVolumes: [VolumeUsage] = []
    private var cachedDriveHealth = DriveHealth()
    private var cachedPower = PowerUsage()
    private var cachedBatteryHealthPercent: Double?

    /// 硬件静态风扇参数缓存：风扇数、每台风扇最低/最高转速、模式键大小写
    private var reportedFanCount = 0
    private var fanForceTestSet: Bool?
    private var hasSampledForceTestOnce = false
    private var cachedMinRPM: [Int: Double] = [:]
    private var cachedMaxRPM: [Int: Double] = [:]
    private var cachedModeKey: [Int: UInt32] = [:]

    private var lastPeripheralSample: TimeInterval?
    private var lastVolumeSample: TimeInterval?
    private var lastDriveHealthSample: TimeInterval?
    private var lastBatteryHealthSample: TimeInterval?
    private var lastLiveThermalSample: TimeInterval?

    private let peripheralInterval: TimeInterval = 5
    private let driveHealthInterval: TimeInterval = 5 * 60
    private let idlePeripheralInterval: TimeInterval = 60

    // 面板隐藏时放慢外设采样，菜单栏不需要这么频繁地更新。
    private var isPanelVisible = false
    private var frequencyReader: CPUFrequencyReader?
    private var frequencyUnavailable = false

    init(probes: Probes? = nil) {
        self.probes = probes
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
        for service in blockStorageServices.values { IOObjectRelease(service) }
        if probes?.matchGPUServices == nil {
            for service in gpuAcceleratorServices { IOObjectRelease(service) }
        }
        if probes?.matchBatteryService == nil {
            if batteryService != 0 { IOObjectRelease(batteryService) }
            if batteryPackService != 0 { IOObjectRelease(batteryPackService) }
        }
    }

    func setPanelVisible(_ isVisible: Bool) {
        isPanelVisible = isVisible
        if isVisible {
            // 上次订阅失败的话，每次打开面板再试一次；Intel 没有簇名会立刻放弃
            frequencyUnavailable = false
        } else {
            frequencyReader?.reset()
        }
    }

    /// 诊断导出按需查询已挂载卷数，不在主采样循环里枚举所有卷
    nonisolated static func mountedVolumeCount() -> Int {
        FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: [.skipHiddenVolumes]
        )?.count ?? 1
    }

    /// livePower：菜单栏显示功耗或温度，面板关着也要按预设模式的节奏读温度、功耗这一块
    func sample(
        forceSlowMetrics: Bool = false, livePower: Bool = false,
        controlOnly: Bool = false, afterWake: Bool = false, recheckVolume: Bool = false
    ) -> SystemSnapshot {
        let now = probes?.now?() ?? Date()
        let uptime = probes?.now == nil ? ProcessInfo.processInfo.systemUptime : now.timeIntervalSinceReferenceDate
        let demand = FanThermalDemand.current
        if hostIdentity == nil {
            hostIdentity = Self.loadHostIdentity()
        }

        let readControlState = demand.needsFanControlState || isPanelVisible || forceSlowMetrics || !hasSampledForceTestOnce
        let readTargets = isPanelVisible || forceSlowMetrics

        let refreshPeripherals = !controlOnly && (forceSlowMetrics || shouldRefresh(
            lastPeripheralSample, at: uptime, interval: isPanelVisible ? peripheralInterval : idlePeripheralInterval
        ))
        if refreshPeripherals {
            refreshBlockStorageServices()
            refreshGPUServices()
            refreshPrimaryInterface()
            lastPeripheralSample = uptime
        }
        var didSampleVolume = false
        if refreshPeripherals || (recheckVolume && shouldRefresh(lastVolumeSample, at: uptime, interval: peripheralInterval)) {
            if let volumes = sampleRootVolume() {
                cachedVolumes = volumes
                didSampleVolume = true
            }
            lastVolumeSample = uptime
        }
        // 允许定时器少量提前，避免两秒一轮的调速偶尔要等到第四秒才有新温度。
        let didSampleChip = refreshPeripherals || ((demand.needsLiveChipTemperature || livePower) &&
            shouldRefresh(lastLiveThermalSample, at: uptime, interval: FanThermalDemand.liveChipInterval - 0.1))
        if didSampleChip {
            cachedPower = samplePower(
                readControlState: readControlState,
                readTargets: readTargets,
                refreshFanCount: reportedFanCount == 0
            )
            lastLiveThermalSample = uptime
        } else {
            // 外设缓存期内只读风扇动态键
            cachedPower.fans = sampleFans(
                readControlState: readControlState,
                readTargets: readTargets,
                refreshFanCount: reportedFanCount == 0
            )
        }

        let driveInterval = demand.needsLiveSSDTemperature
            ? min(driveHealthInterval, FanThermalDemand.liveSSDInterval)
            : driveHealthInterval
        let effectiveDriveInterval = forceSlowMetrics ? min(driveInterval, FanThermalDemand.liveSSDInterval) : driveInterval
        let didSampleSSD = afterWake || ((!controlOnly || demand.needsLiveSSDTemperature) &&
            shouldRefresh(lastDriveHealthSample, at: uptime, interval: effectiveDriveInterval))
        if didSampleSSD {
            var temp = Double.nan
            var warning: UInt8 = 0
            var isInternal = ObjCBool(false)
            if FanitoNVMeSMARTRead(&temp, &warning, &isInternal), temp.isFinite {
                cachedDriveHealth = DriveHealth(
                    smartStatus: warning == 0 ? "Verified" : "Warning",
                    temperatureCelsius: temp,
                    temperatureIsStale: false,
                    temperatureSource: isInternal.boolValue ? "NVMe SMART (internal)" : "NVMe SMART (external)"
                )
            } else if let fallback = sampleSSDFallbackTemperature() {
                cachedDriveHealth = DriveHealth(
                    temperatureCelsius: fallback,
                    temperatureIsStale: false,
                    temperatureSource: hostIdentity?.isIntel == true ? "SMC TH keys" : "HID NAND"
                )
            } else {
                // 读取失败：保留旧值给监控显示，但标成过期，曲线据此走「读不到温度」
                cachedDriveHealth.temperatureIsStale = true
            }
            lastDriveHealthSample = uptime
        }

        if isPanelVisible, refreshPeripherals, cachedPower.batteryPercent != nil,
           shouldRefresh(lastBatteryHealthSample, at: uptime, interval: cachedBatteryHealthPercent == nil ? 5 * 60 : 60 * 60) {
            lastBatteryHealthSample = uptime
            // 系统报告不能阻塞传感器采样和风扇控制，读取结果由下一次快照带出。
            Task {
                cachedBatteryHealthPercent = await Task.detached(priority: .utility) {
                    Self.readBatteryHealth()
                }.value
            }
        }
        cachedPower.batteryHealthPercent = cachedPower.batteryPercent == nil ? nil : cachedBatteryHealthPercent
        cachedPower.reportedFanCount = reportedFanCount
        cachedPower.fanForceTestSet = fanForceTestSet

        return SystemSnapshot(
            date: now,
            sampledAt: uptime,
            didSampleChip: didSampleChip,
            didSampleSSD: didSampleSSD,
            didSampleVolume: didSampleVolume,
            host: hostIdentity?.details ?? HostDetails(),
            cpu: controlOnly ? CPUUsage() : sampleCPU(),
            memory: controlOnly ? MemoryUsage() : sampleMemory(),
            network: controlOnly ? NetworkUsage() : sampleNetwork(at: uptime),
            diskActivity: controlOnly ? DiskActivity() : sampleDiskActivity(at: uptime),
            driveHealth: cachedDriveHealth,
            volumes: cachedVolumes,
            power: cachedPower,
            gpuDevices: [],
            gpu: controlOnly ? GPUUsage() : sampleGPU(allowRefreshIfEmpty: !refreshPeripherals),
            thermalPressure: controlOnly ? nil : ThermalPressure(rawValue: Int(FanitoThermalPressureLevel())),
            cpuFrequency: controlOnly || !isPanelVisible ? nil : sampleCPUFrequency()
        )
    }

    /// 只在面板或设置页显示实时数据时读；订阅失败后这次打开期间不再尝试
    private func sampleCPUFrequency() -> CPUFrequency? {
        if frequencyReader == nil, !frequencyUnavailable {
            let names = Set(hostIdentity.map { Array($0.details.coreClusters.values) } ?? [])
            frequencyReader = CPUFrequencyReader(names: names)
            frequencyUnavailable = frequencyReader == nil
        }
        return frequencyReader?.read()
    }

    private func shouldRefresh(_ previous: TimeInterval?, at uptime: TimeInterval, interval: TimeInterval) -> Bool {
        guard let previous else { return true }
        return uptime - previous >= interval
    }

    // MARK: - CPU & 内存

    func sampleCPU() -> CPUUsage {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let result = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &info,
            &infoCount
        )

        guard result == KERN_SUCCESS, let info else { return CPUUsage() }
        defer {
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let count = Int(cpuCount)
        let stateCount = Int(CPU_STATE_MAX)
        let hasPrevious = previousCPUTicks.count == count
        if !hasPrevious {
            previousCPUTicks = []
            previousCPUTicks.reserveCapacity(count)
            for index in 0..<count {
                let offset = index * stateCount
                previousCPUTicks.append(CPUTicks(
                    user: UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_USER)])),
                    system: UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_SYSTEM)])),
                    idle: UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_IDLE)])),
                    nice: UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_NICE)]))
                ))
            }
            return CPUUsage(perCore: Array(repeating: 0, count: count))
        }

        var perCore = [Double](repeating: 0, count: count)
        var totalUser: UInt64 = 0
        var totalSystem: UInt64 = 0
        var totalIdle: UInt64 = 0
        var totalNice: UInt64 = 0

        for index in 0..<count {
            let offset = index * stateCount
            let u = UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_USER)]))
            let s = UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_SYSTEM)]))
            let i = UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_IDLE)]))
            let n = UInt64(UInt32(bitPattern: info[offset + Int(CPU_STATE_NICE)]))

            let prev = previousCPUTicks[index]
            let du = tickDelta(u, previous: prev.user)
            let ds = tickDelta(s, previous: prev.system)
            let di = tickDelta(i, previous: prev.idle)
            let dn = tickDelta(n, previous: prev.nice)

            previousCPUTicks[index] = CPUTicks(user: u, system: s, idle: i, nice: n)

            totalUser &+= du
            totalSystem &+= ds
            totalIdle &+= di
            totalNice &+= dn

            let coreTotal = du &+ ds &+ di &+ dn
            if coreTotal > 0 {
                perCore[index] = Double(du &+ ds &+ dn) / Double(coreTotal) * 100
            }
        }

        let grandTotal = totalUser &+ totalSystem &+ totalIdle &+ totalNice
        guard grandTotal > 0 else { return CPUUsage(perCore: perCore) }
        let invTotal = 100.0 / Double(grandTotal)
        return CPUUsage(
            total: Double(totalUser &+ totalSystem &+ totalNice) * invTotal,
            user: Double(totalUser) * invTotal,
            system: Double(totalSystem) * invTotal,
            nice: Double(totalNice) * invTotal,
            idle: Double(totalIdle) * invTotal,
            perCore: perCore
        )
    }

    private func tickDelta(_ current: UInt64, previous: UInt64) -> UInt64 {
        if current >= previous { return current - previous }
        return UInt64(UInt32.max) - previous + current + 1
    }

    func sampleMemory() -> MemoryUsage {
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(hostPort, HOST_VM_INFO64, rebound, &count)
            }
        }

        guard result == KERN_SUCCESS else { return MemoryUsage() }

        let pageSize = Self.kernelPageSize
        let total = Self.physicalMemoryBytes
        let free = UInt64(statistics.free_count) * pageSize
        let cached = UInt64(statistics.external_page_count) * pageSize
        let wired = UInt64(statistics.wire_count) * pageSize
        let compressed = UInt64(statistics.compressor_page_count) * pageSize
        let used = total > free + cached ? total - free - cached : 0

        return MemoryUsage(
            totalBytes: total,
            usedBytes: used,
            freeBytes: free,
            cachedBytes: cached,
            wiredBytes: wired,
            compressedBytes: compressed,
            pressure: sampleMemoryPressure()
        )
    }

    private func sampleMemoryPressure() -> MemoryPressureLevel {
        var rawValue: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(
            "kern.memorystatus_vm_pressure_level",
            &rawValue,
            &size,
            nil,
            0
        ) == 0 else {
            return .unavailable
        }
        switch rawValue {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unavailable
        }
    }

    // MARK: - 网络（单接口 sysctl NET_RT_IFLIST2）

    private func ensureDynamicStore() -> SCDynamicStore? {
        if let dynamicStore { return dynamicStore }
        if let created = SCDynamicStoreCreate(nil, "Fanito" as CFString, nil, nil) {
            dynamicStore = created
            return created
        }
        return nil
    }

    private func refreshPrimaryInterface() {
        let primary: String?
        if let createStore = probes?.createDynamicStore {
            if probeDynamicStore == nil {
                probeDynamicStore = createStore()
            }
            if let store = probeDynamicStore {
                primary = probes?.readPrimaryInterfaceName?(store)
            } else {
                primary = nil
            }
        } else if let store = ensureDynamicStore() {
            let ipv4 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
            if let v4 = ipv4?["PrimaryInterface"] as? String {
                primary = v4
            } else {
                let ipv6 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv6" as CFString) as? [String: Any]
                primary = ipv6?["PrimaryInterface"] as? String
            }
        } else {
            primary = nil
        }

        // 每次低频刷新都重新解析 ifindex，兼容同名网卡（USB 网卡 / VPN utun）重连换索引
        let resolvedIndex: UInt32
        if let primary {
            resolvedIndex = probes?.resolveInterfaceIndex?(primary) ?? if_nametoindex(primary)
        } else {
            resolvedIndex = 0
        }

        if primary != primaryInterfaceName || resolvedIndex != primaryInterfaceIndex {
            primaryInterfaceName = primary
            primaryInterfaceIndex = resolvedIndex
            previousNetworkBytes = nil
        }
    }

    private func readPrimaryInterfaceBytes() -> (received: UInt64, sent: UInt64)? {
        guard primaryInterfaceIndex != 0 else { return nil }
        if let customRead = probes?.readInterfaceBytes {
            return customRead(primaryInterfaceIndex)
        }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(primaryInterfaceIndex)]
        var length = networkBuffer.count
        var rc = sysctl(&mib, 6, &networkBuffer, &length, nil, 0)
        if rc != 0 && errno == ENOMEM {
            var needed = 0
            guard sysctl(&mib, 6, nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
            networkBuffer = [UInt8](repeating: 0, count: needed + 512)
            length = networkBuffer.count
            rc = sysctl(&mib, 6, &networkBuffer, &length, nil, 0)
        }
        guard rc == 0, length >= MemoryLayout<if_msghdr2>.size else { return nil }

        return networkBuffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let base = raw.baseAddress!.advanced(by: offset)
                let hdr = base.loadUnaligned(as: if_msghdr.self)
                let msgLen = Int(hdr.ifm_msglen)
                guard msgLen > 0, offset + msgLen <= length else { break }
                if hdr.ifm_type == UInt8(RTM_IFINFO2), msgLen >= MemoryLayout<if_msghdr2>.size {
                    let info = base.loadUnaligned(as: if_msghdr2.self)
                    let flags = info.ifm_flags
                    let isActive = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                    let isLoopback = (flags & IFF_LOOPBACK) != 0
                    guard isActive && !isLoopback else { return nil }
                    return (info.ifm_data.ifi_ibytes, info.ifm_data.ifi_obytes)
                }
                offset += msgLen
            }
            return nil
        }
    }

    private func sampleNetwork(at uptime: TimeInterval) -> NetworkUsage {
        // 单次 sysctl 读取失败时保留最后一次有效计数与时间，绝不用 0 覆盖基线制造虚假尖峰
        guard let counters = readPrimaryInterfaceBytes() else {
            return NetworkUsage(
                downloadBytesPerSecond: 0,
                uploadBytesPerSecond: 0,
                totalReceivedBytes: previousNetworkBytes?.received ?? 0,
                totalSentBytes: previousNetworkBytes?.sent ?? 0,
                primaryInterfaceName: primaryInterfaceName
            )
        }

        let received = counters.received
        let sent = counters.sent
        let elapsed = previousNetworkBytes.map { uptime - $0.uptime } ?? 0
        let hasSameInterface = previousNetworkBytes?.interfaceName == primaryInterfaceName
            && previousNetworkBytes?.interfaceIndex == primaryInterfaceIndex
        let previousReceived = hasSameInterface ? (previousNetworkBytes?.received ?? received) : received
        let previousSent = hasSameInterface ? (previousNetworkBytes?.sent ?? sent) : sent
        let receivedDelta = received >= previousReceived ? received - previousReceived : 0
        let sentDelta = sent >= previousSent ? sent - previousSent : 0
        let download = elapsed > 0 ? Double(receivedDelta) / elapsed : 0
        let upload = elapsed > 0 ? Double(sentDelta) / elapsed : 0
        previousNetworkBytes = (primaryInterfaceName, primaryInterfaceIndex, received, sent, uptime)

        return NetworkUsage(
            downloadBytesPerSecond: download,
            uploadBytesPerSecond: upload,
            totalReceivedBytes: received,
            totalSentBytes: sent,
            primaryInterfaceName: primaryInterfaceName
        )
    }

    // MARK: - 磁盘与卷

    private func sampleRootVolume() -> [VolumeUsage]? {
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
                name: "Macintosh HD",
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

    private func refreshBlockStorageServices() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOBlockStorageDriver"),
            &iterator
        ) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        var matched: [UInt64: io_service_t] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, matched[id] == nil {
                matched[id] = service
            } else {
                IOObjectRelease(service)
            }
            service = IOIteratorNext(iterator)
        }
        for old in blockStorageServices.values { IOObjectRelease(old) }
        blockStorageServices = matched
        diskCounters.retainDevices(in: matched)
    }

    private func sampleDiskActivity(at uptime: TimeInterval) -> DiskActivity {
        if blockStorageServices.isEmpty {
            refreshBlockStorageServices()
        }
        return diskCounters.sample(blockStorageServices, at: uptime) { service in
            registryProperty(service, "Statistics" as CFString) as? [String: Any]
        }
    }

    // MARK: - 电池、温度与风扇

    private func samplePower(
        readControlState: Bool,
        readTargets: Bool,
        refreshFanCount: Bool
    ) -> PowerUsage {
        let telemetry = sampleBatteryTelemetry()
        let thermals = sampleThermals(
            readControlState: readControlState,
            readTargets: readTargets,
            refreshFanCount: refreshFanCount
        )
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as Array
        let descriptions = sources.compactMap {
            IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any]
        }
        let battery = Self.internalBattery(in: descriptions)
        // 笔记本优先用电池遥测的整机负载；台式机等没有时读 SMC 的 PSTR
        let telemetryLoad = SensorLimits.plausibleSystemWatts(telemetry.systemLoadWatts)
        let systemLoad = telemetryLoad
            ?? SensorLimits.plausibleSystemWatts(smcReader.value(forKeyCode: Self.systemPowerKey))
        let systemLoadSource = systemLoad == nil ? nil : (telemetryLoad != nil ? "battery telemetry" : "SMC PSTR")

        var power = PowerUsage(
            // 没有内置电池的 Mac 一直接着电
            isExternalPowerConnected: battery == nil ? true : telemetry.isExternalPowerConnected,
            batteryTemperatureCelsius: telemetry.batteryTemperatureCelsius,
            cycleCount: telemetry.cycleCount,
            voltageVolts: telemetry.voltageVolts,
            currentAmps: telemetry.currentAmps,
            systemLoadWatts: systemLoad,
            systemLoadSource: systemLoadSource,
            adapterInputWatts: telemetry.adapterInputWatts,
            cpuTemperatureCelsius: thermals.cpu?.value,
            gpuTemperatureCelsius: thermals.gpu?.value,
            cpuTemperatureSource: thermals.cpu?.source,
            gpuTemperatureSource: thermals.gpu?.source,
            temperatureSensors: (thermals.cpu?.sensors ?? []) + (thermals.gpu?.sensors ?? []),
            fans: thermals.fans
        )
        guard let battery else { return power }

        let current = battery[kIOPSCurrentCapacityKey] as? Double
        let maximum = battery[kIOPSMaxCapacityKey] as? Double
        if let current, let maximum, maximum > 0 {
            power.batteryPercent = current / maximum * 100
        }
        let charging = battery[kIOPSIsChargingKey] as? Bool ?? false
        let minutes = battery[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
        power.isCharging = charging
        power.timeRemainingMinutes = minutes.flatMap { $0 >= 0 ? $0 : nil }
        return power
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

    private func sampleThermals(
        readControlState: Bool,
        readTargets: Bool,
        refreshFanCount: Bool
    ) -> (cpu: TemperatureReading?, gpu: TemperatureReading?, fans: [FanUsage]) {
        var rawCPU = Double.nan
        var rawGPU = Double.nan
        let isIntel = hostIdentity?.isIntel == true
        // Intel 没有 Apple 芯片的 HID 温度服务，不用白白枚举
        if !isIntel {
            FanitoAppleSiliconChipTemperatures(&rawCPU, &rawGPU)
        }
        let tableLabel = { AppleChipSensors.smcTableSource(brand: self.hostIdentity?.details.chip ?? "") }
        let cpu = AppleChipSensors.resolveCPU(
            hid: rawCPU.isFinite ? .single(source: "HID MTR", name: "CPU MTR average", value: rawCPU) : nil,
            keyTable: {
                guard let keys = self.hostIdentity?.cpuSMCKeyCodes, !keys.isEmpty else { return nil }
                return self.readSMCTemperatures(keyCodes: keys, source: tableLabel(), label: "CPU")
            },
            intel: {
                guard isIntel else { return nil }
                return self.readSMCTemperatures(keyCodes: Self.intelCoreKeyCodes, source: "Intel SMC core keys", label: "CPU")
                    ?? self.readSMCTemperatures(keyCodes: Self.intelPackageKeyCodes, source: "Intel SMC package keys", label: "CPU")
            },
            tdie: {
                // 只在前面都读不到时才枚举 tdie 服务
                guard !isIntel else { return nil }
                let rawTdie = FanitoHIDTdieTemperature()
                return rawTdie.isFinite ? .single(source: "PMU tdie", name: "CPU PMU tdie average", value: rawTdie) : nil
            }
        )
        let gpu = AppleChipSensors.resolveGPU(
            hid: rawGPU.isFinite ? .single(source: "HID MTR", name: "GPU MTR average", value: rawGPU) : nil,
            keyTable: {
                guard let keys = self.hostIdentity?.gpuSMCKeyCodes, !keys.isEmpty else { return nil }
                return self.readSMCTemperatures(keyCodes: keys, source: tableLabel(), label: "GPU")
            },
            intel: {
                guard isIntel else { return nil }
                return self.readSMCTemperatures(keyCodes: Self.intelGPUKeyCodes, source: "Intel SMC GPU keys", label: "GPU")
            }
        )

        let fans = sampleFans(
            readControlState: readControlState,
            readTargets: readTargets,
            refreshFanCount: refreshFanCount
        )
        return (cpu, gpu, fans)
    }

    /// 风扇读取：硬件常量（FNum、最低/最高转速、模式键大小写）缓存，只读变化字段
    private func sampleFans(
        readControlState: Bool,
        readTargets: Bool,
        refreshFanCount: Bool
    ) -> [FanUsage] {
        if refreshFanCount || reportedFanCount == 0 {
            reportedFanCount = min(8, max(0, Int(smcReader.value(forKeyCode: Self.fanNumKey) ?? 0)))
        }
        let fanCount = reportedFanCount
        if readControlState {
            fanForceTestSet = smcReader.value(forKeyCode: Self.fanForceTestKey).map { $0 != 0 }
            hasSampledForceTestOnce = true
        }
        guard fanCount > 0 else { return [] }

        var result: [FanUsage] = []
        result.reserveCapacity(fanCount)
        for index in 0..<fanCount {
            let keys = Self.fanKeys[index]
            guard let speed = smcReader.value(forKeyCode: keys.actual), SensorLimits.isPlausibleFanSpeed(speed) else { continue }
            let name = fanCount == 2
                ? (index == 0 ? "Left fan" : "Right fan")
                : "Fan \(index + 1)"

            let minRPM: Double?
            if let cached = cachedMinRPM[index] {
                minRPM = cached
            } else if let fetched = smcReader.value(forKeyCode: keys.minimum), SensorLimits.isPlausibleFanSpeed(fetched) {
                cachedMinRPM[index] = fetched
                minRPM = fetched
            } else {
                minRPM = nil
            }

            let maxRPM: Double?
            if let cached = cachedMaxRPM[index] {
                maxRPM = cached
            } else if let fetched = smcReader.value(forKeyCode: keys.maximum), SensorLimits.isPlausibleFanSpeed(fetched), fetched > 0 {
                cachedMaxRPM[index] = fetched
                maxRPM = fetched
            } else {
                maxRPM = nil
            }

            let targetRPM: Double? = readTargets ? smcReader.value(forKeyCode: keys.target) : nil

            let isManual: Bool?
            if readControlState {
                let modeValue: Double?
                if let knownKey = cachedModeKey[index] {
                    if let v = smcReader.value(forKeyCode: knownKey) {
                        modeValue = v
                    } else {
                        let fallbackKey = knownKey == keys.modeLower ? keys.modeUpper : keys.modeLower
                        if let v = smcReader.value(forKeyCode: fallbackKey) {
                            cachedModeKey[index] = fallbackKey
                            modeValue = v
                        } else {
                            modeValue = nil
                        }
                    }
                } else if let v = smcReader.value(forKeyCode: keys.modeLower) {
                    cachedModeKey[index] = keys.modeLower
                    modeValue = v
                } else if let v = smcReader.value(forKeyCode: keys.modeUpper) {
                    cachedModeKey[index] = keys.modeUpper
                    modeValue = v
                } else {
                    modeValue = nil
                }
                // 和控制服务的判断一致：只有 0（自动）和 3（macOS 接管中）算在 macOS 手里，1、2 都是手动 / 强制
                isManual = modeValue.map { $0 != 0 && $0 != 3 }
            } else {
                isManual = nil
            }

            result.append(FanUsage(
                index: index,
                name: name,
                revolutionsPerMinute: speed,
                minimumRPM: minRPM,
                maximumRPM: maxRPM,
                targetRPM: targetRPM,
                isManual: isManual
            ))
        }
        return result
    }

    /// SMART 读不到时的兜底：Apple 芯片读内置闪存的 HID 温度，Intel 读 SMC 的 TH 系列键
    private func sampleSSDFallbackTemperature() -> Double? {
        if hostIdentity?.isIntel == true {
            return averageSMCTemperatures(keyCodes: Self.intelSSDKeyCodes)
        }
        let nand = FanitoHIDNANDTemperature()
        return nand.isFinite ? nand : nil
    }

    private func averageSMCTemperatures(keyCodes: [UInt32]) -> Double? {
        readSMCTemperatures(keyCodes: keyCodes, source: "", label: "")?.value
    }

    /// 读一组 SMC 温度键，只保留有效读数；返回的传感器就是参与平均的那些
    private func readSMCTemperatures(keyCodes: [UInt32], source: String, label: String) -> TemperatureReading? {
        var sensors: [TemperatureSensor] = []
        for code in keyCodes {
            if let value = smcReader.value(forKeyCode: code), SensorLimits.temperature.contains(value) {
                sensors.append(TemperatureSensor(name: label + " " + Self.keyName(code), valueCelsius: value))
            }
        }
        return TemperatureReading(source: source, sensors: sensors)
    }

    private static func keyName(_ code: UInt32) -> String {
        String(unsafeUninitializedCapacity: 4) { buffer in
            for index in 0..<4 { buffer[index] = UInt8(truncatingIfNeeded: code >> UInt32(24 - 8 * index)) }
            return 4
        }
    }

    /// 仅缓存成功查找到的电池服务句柄；首次查找返回 0 时不锁死，后续外设刷新自动重试
    private func ensureBatteryServices() {
        if batteryService == 0 {
            if let customMatch = probes?.matchBatteryService {
                batteryService = customMatch()
            } else {
                batteryService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            }
            if batteryService != 0, probes?.matchBatteryService == nil {
                // 使用 takeRetainedValue() 释放临时查询结果，避免 CF 引用泄漏
                let hasDirectTemp = registryProperty(batteryService, "Temperature" as CFString) != nil
                if !hasDirectTemp {
                    batteryPackService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
                    batteryUsesPackTemperature = batteryPackService != 0
                }
            }
        }
    }

    private func resetBatteryServices() {
        if probes?.matchBatteryService == nil {
            if batteryService != 0 { IOObjectRelease(batteryService) }
            if batteryPackService != 0 { IOObjectRelease(batteryPackService) }
        }
        batteryService = 0
        batteryPackService = 0
        batteryUsesPackTemperature = false
    }

    private func registryProperty(_ service: io_service_t, _ key: CFString) -> Any? {
        IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func sampleBatteryTelemetry() -> PowerUsage {
        ensureBatteryServices()
        guard batteryService != 0 else { return PowerUsage() }

        if let customRead = probes?.readBatteryTelemetry {
            if let telemetry = customRead(batteryService) {
                return telemetry
            }
            resetBatteryServices()
            return PowerUsage()
        }

        let externalNumber = registryProperty(batteryService, "ExternalConnected" as CFString) as? NSNumber
        let cycleCount = (registryProperty(batteryService, "CycleCount" as CFString) as? NSNumber)?.intValue
        let voltageNumber = registryProperty(batteryService, "Voltage" as CFString) as? NSNumber
        let currentNumber = registryProperty(batteryService, "InstantAmperage" as CFString) as? NSNumber
        let powerTelemetry = registryProperty(batteryService, "PowerTelemetryData" as CFString) as? [String: Any]

        // 缓存句柄若在睡眠唤醒等场景下失效（所有核心属性都读不到），重置以便下次重连
        if externalNumber == nil && voltageNumber == nil && powerTelemetry == nil {
            resetBatteryServices()
            return PowerUsage()
        }

        let externalPowerConnected = externalNumber?.boolValue ?? false
        let voltage = voltageNumber.map { $0.doubleValue / 1_000 }
        // 电流带符号：放电时是负数
        let current = currentNumber.map { Double($0.int64Value) / 1_000 }
        let systemLoad = (powerTelemetry?["SystemLoad"] as? NSNumber).map { $0.doubleValue / 1_000 }
        let adapterInput = (powerTelemetry?["SystemPowerIn"] as? NSNumber).map { $0.doubleValue / 1_000 }

        var temperatureNumber = registryProperty(batteryService, "Temperature" as CFString) as? NSNumber
        if temperatureNumber == nil, batteryUsesPackTemperature, batteryPackService != 0 {
            let packData = registryProperty(batteryPackService, "BatteryData" as CFString) as? [String: Any]
            temperatureNumber = packData?["Temperature"] as? NSNumber
        }
        if temperatureNumber == nil {
            let batteryData = registryProperty(batteryService, "BatteryData" as CFString) as? [String: Any]
            temperatureNumber = batteryData?["Temperature"] as? NSNumber
        }
        let temperature = temperatureNumber.map { $0.doubleValue / 100 }

        return PowerUsage(
            isExternalPowerConnected: externalPowerConnected,
            batteryTemperatureCelsius: temperature,
            cycleCount: cycleCount,
            voltageVolts: voltage,
            currentAmps: current,
            systemLoadWatts: systemLoad,
            adapterInputWatts: adapterInput
        )
    }

    // MARK: - GPU

    /// 在低频外设刷新或当前列表为空时重新枚举：首次失败可自动重试，也能发现后来接入的 eGPU
    private func refreshGPUServices() {
        if let customMatch = probes?.matchGPUServices {
            if let matched = customMatch() {
                gpuAcceleratorServices = matched
            }
            return
        }

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        ) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }

        var matched: [io_service_t] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            matched.append(service)
            service = IOIteratorNext(iterator)
        }
        for old in gpuAcceleratorServices { IOObjectRelease(old) }
        gpuAcceleratorServices = matched
    }

    private func sampleGPU(allowRefreshIfEmpty: Bool) -> GPUUsage {
        if allowRefreshIfEmpty, gpuAcceleratorServices.isEmpty {
            refreshGPUServices()
        }
        var utilization: Double?
        for service in gpuAcceleratorServices {
            if let customRead = probes?.readGPUUtilization {
                if let value = customRead(service) {
                    utilization = max(utilization ?? 0, value)
                }
                continue
            }
            let statistics = registryProperty(service, "PerformanceStatistics" as CFString) as? [String: Any]
            let agc = registryProperty(service, "AGCInfo" as CFString) as? [String: Any]
            if let value = Self.gpuUtilization(statistics: statistics, agcInfo: agc) {
                utilization = max(utilization ?? 0, value)
            }
        }
        return GPUUsage(utilizationPercent: utilization)
    }

    /// 双显卡机型的独显休眠时统计是陈旧的，跳过；两个占用键都没有就当没读到，不当 0
    nonisolated static func gpuUtilization(statistics: [String: Any]?, agcInfo: [String: Any]?) -> Double? {
        if let poweredOff = agcInfo?["poweredOffByAGC"] as? NSNumber, poweredOff.intValue != 0 { return nil }
        guard let statistics else { return nil }
        return ((statistics["Device Utilization %"] ?? statistics["GPU Activity(%)"]) as? NSNumber)?.doubleValue
    }

    // MARK: - 主机信息（仅启动初始化一次）

    private static func loadHostIdentity() -> HostIdentity {
        let chip = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let cores = loadCores(chip: chip)
        let details = HostDetails(
            name: "",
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
        return HostIdentity(
            details: details,
            cpuSMCKeyCodes: (AppleChipSensors.smcKeys(brand: chip)?.cpu ?? []).compactMap(SMCSensorReader.fourCharacterCode),
            gpuSMCKeyCodes: (AppleChipSensors.smcKeys(brand: chip)?.gpu ?? []).compactMap(SMCSensorReader.fourCharacterCode),
            isIntel: chip.hasPrefix("Intel")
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

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// 按芯片代际选 SMC 温度键表。各代键名重叠但含义不同，只能按代际单独读，不能合并
nonisolated enum AppleChipSensors {
    /// "Apple M5 Pro" 的代数 5；"M1" 不会误配 "M10"
    static func generation(brand: String) -> Int? {
        guard brand.hasPrefix("Apple M") else { return nil }
        let rest = brand.dropFirst("Apple M".count)
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, rest.dropFirst(digits.count).first.map({ $0 == " " }) ?? true else { return nil }
        return Int(digits)
    }

    static func smcKeys(brand: String) -> (cpu: [String], gpu: [String])? {
        if brand.contains("A18 Pro") {
            return (["Te05", "Te0S", "Tp05", "Tp0D"], ["Tg05", "Tg0D", "Tg0L", "Tg0e"])
        }
        guard let generation = generation(brand: brand) else { return nil }
        // 同代里 Pro/Max/Ultra 与基础款的 GPU 键不同
        let isBase = !brand.split(separator: " ").contains { ["Pro", "Max", "Ultra"].contains($0) }
        switch generation {
        case 1:
            return (["Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b"],
                    ["Tg05", "Tg0D", "Tg0L", "Tg0T"])
        case 2:
            return (["Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0X", "Tp0b", "Tp0f", "Tp0j"],
                    ["Tg0f", "Tg0j"])
        case 3:
            return (["Te05", "Te0L", "Te0P", "Te0S",
                     "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
                     "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"],
                    ["Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A"])
        case 4:
            return (["Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"],
                    ["Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"] + (isBase ? ["Tg0G", "Tg0H"] : ["Tg1U", "Tg1k"]))
        case 5:
            // 基础版 M5 的键表是 10 键实测，Pro/Max/Ultra 是 18 键布局，GPU 键两者相同
            return (isBase
                    ? ["Tp00", "Tp04", "Tp0C", "Tp0G", "Tp0X", "Tp0a", "Tp0y", "Tp12", "Tp16", "Tp1E"]
                    : ["Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R", "Tp0U",
                       "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y"],
                    ["Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g"])
        case 6:
            return (["Tp0j", "Tp0g", "Tp09", "Tp07", "Tp0m", "Tp0L", "Tp0I", "Tp0d", "Tp0E",
                     "Tp0G", "Tp0b", "Tp05", "Te07", "Te08", "Te09", "Te0c", "Te0h", "Te0i"],
                    ["Tg1e", "Tg0d", "Tg0c", "Tg0b", "Tg1c", "Tg1d", "Tg07", "Tg1f", "Tg09", "Tg0a", "Tg1g", "Tg1h"])
        default:
            return nil // 未知新代际不猜键
        }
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

/// 一次温度读数：实际采用的来源，以及参与平均的有效传感器（HID 与 PMU 只给得出组平均，按一项记录）
nonisolated struct TemperatureReading: Sendable {
    let source: String
    let sensors: [TemperatureSensor]
    let value: Double

    init?(source: String, sensors: [TemperatureSensor]) {
        guard !sensors.isEmpty else { return nil }
        self.source = source
        self.sensors = sensors
        value = sensors.reduce(0) { $0 + $1.valueCelsius } / Double(sensors.count)
    }

    static func single(source: String, name: String, value: Double) -> TemperatureReading? {
        TemperatureReading(source: source, sensors: [TemperatureSensor(name: name, valueCelsius: value)])
    }
}

nonisolated extension AppleChipSensors {
    /// SMC 键表来源的标注，如 "SMC M5 table"
    static func smcTableSource(brand: String) -> String {
        if brand.contains("A18 Pro") { return "SMC A18 Pro table" }
        guard let generation = generation(brand: brand) else { return "SMC table" }
        return "SMC M\(generation) table"
    }

    /// CPU 温度取值顺序：HID MTR → 按代际的 SMC 键表 →（Intel 键表）→ PMU tdie 平均；后面的只在前面都没读到时才执行
    static func resolveCPU(
        hid: TemperatureReading?,
        keyTable: () -> TemperatureReading?,
        intel: () -> TemperatureReading?,
        tdie: () -> TemperatureReading?
    ) -> TemperatureReading? {
        hid ?? keyTable() ?? intel() ?? tdie()
    }

    /// GPU 温度取值顺序：HID MTR → 按代际的 SMC 键表 → Intel 键表
    static func resolveGPU(
        hid: TemperatureReading?,
        keyTable: () -> TemperatureReading?,
        intel: () -> TemperatureReading?
    ) -> TemperatureReading? {
        hid ?? keyTable() ?? intel()
    }
}
