import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration

/// 单独的串行上下文持有系统统计所需的端口、上轮计数和订阅。
nonisolated final class PeripheralReader {
    private let probes: SystemSampler.Probes?
    private var frequencyReader: CPUFrequencyReader?
    private var frequencyUnavailable = false
    private let smcReader = SMCSensorReader()
    private static let systemPowerKey: UInt32 = 0x5053_5452
    private struct CPUTicks {
        var user: UInt64
        var system: UInt64
        var idle: UInt64
        var nice: UInt64
    }

    private static let physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
    private static let kernelPageSize = UInt64(vm_kernel_page_size)

    private let hostPort = mach_host_self()
    private var previousCPUTicks: [CPUTicks] = []
    private var previousNetworkBytes: (
        interfaceName: String?,
        interfaceIndex: UInt32,
        received: UInt64,
        sent: UInt64,
        uptime: TimeInterval
    )?
    private var diskCounters = SystemSampler.DiskCounters()
    // 持久化复用有效系统句柄；仅缓存成功结果，首次失败会在后续刷新时重试
    private var dynamicStore: SCDynamicStore?
    private var probeDynamicStore: AnyObject?
    private var networkBuffer = [UInt8](repeating: 0, count: 4096)
    private var primaryInterfaceName: String?
    private var primaryInterfaceIndex: UInt32 = 0

    private var blockStorageServices: [UInt64: io_service_t] = [:]
    private var batteryService: io_service_t = 0

    init(probes: SystemSampler.Probes? = nil) {
        self.probes = probes
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
        for service in blockStorageServices.values { IOObjectRelease(service) }
        if probes?.matchBatteryService == nil, batteryService != 0 { IOObjectRelease(batteryService) }
    }

    func read(_ demand: SamplingDemand, at uptime: TimeInterval, refresh: Bool,
              names: Set<String>, visible: Bool, reset: Bool) -> Results {
        if reset {
            previousNetworkBytes = nil
            frequencyReader = nil
            frequencyUnavailable = false
        }
        if probes == nil, refresh, demand.disk { refreshBlockStorageServices() }
        if demand.network, refresh || primaryInterfaceName == nil { refreshPrimaryInterface() }
        return Results(
            cpu: demand.cpu ? sampleCPU() : CPUUsage(),
            memory: demand.memory ? sampleMemory() : MemoryUsage(),
            network: demand.network ? sampleNetwork(at: uptime) : NetworkUsage(),
            disk: demand.disk ? sampleDiskActivity(at: uptime) : DiskActivity(),
            power: demand.power ? samplePower() : nil,
            frequency: visible && demand.cpu && probes == nil ? sampleCPUFrequency(names: names) : nil
        )
    }

    struct Results: Sendable {
        let cpu: CPUUsage
        let memory: MemoryUsage
        let network: NetworkUsage
        let disk: DiskActivity
        let power: PowerUsage?
        let frequency: CPUFrequency?
    }

    /// 只在面板或设置页显示实时数据时读；订阅失败后这次打开期间不再尝试
    private func sampleCPUFrequency(names: Set<String>) -> CPUFrequency? {
        if frequencyReader == nil, !frequencyUnavailable {
            frequencyReader = CPUFrequencyReader(names: names)
            frequencyUnavailable = frequencyReader == nil
        }
        return frequencyReader?.read()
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

        guard result == KERN_SUCCESS, let info else { return CPUUsage(isAvailable: false) }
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
            return CPUUsage(perCore: Array(repeating: 0, count: count), isAvailable: false)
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
        guard grandTotal > 0 else { return CPUUsage(perCore: perCore, isAvailable: false) }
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
        if let probes {
            guard let createStore = probes.createDynamicStore else { return }
            if probeDynamicStore == nil {
                probeDynamicStore = createStore()
            }
            if let store = probeDynamicStore {
                primary = probes.readPrimaryInterfaceName?(store)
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
            primaryInterfaceName: primaryInterfaceName,
            isAvailable: hasSameInterface && elapsed > 0
        )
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
        if probes != nil { return DiskActivity() }
        if blockStorageServices.isEmpty {
            refreshBlockStorageServices()
        }
        return diskCounters.sample(blockStorageServices, at: uptime) { service in
            registryProperty(service, "Statistics" as CFString) as? [String: Any]
        }
    }

    private func samplePower() -> PowerUsage {
        let telemetry = sampleBatteryTelemetry()
        guard probes == nil else { return telemetry }
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as Array
        let descriptions = sources.compactMap {
            IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any]
        }
        let battery = SystemSampler.internalBattery(in: descriptions)
        // 笔记本优先用电池遥测的整机负载；台式机等没有时读 SMC 的 PSTR
        let telemetryLoad = SensorLimits.plausibleSystemWatts(telemetry.systemLoadWatts)
        let systemLoad = telemetryLoad
            ?? SensorLimits.plausibleSystemWatts(smcReader.value(forKeyCode: Self.systemPowerKey))
        let systemLoadSource = systemLoad == nil ? nil : (telemetryLoad != nil ? "battery telemetry" : "SMC PSTR")

        var power = PowerUsage(
            // 没有内置电池的 Mac 一直接着电
            isExternalPowerConnected: battery == nil ? true : telemetry.isExternalPowerConnected,
            cycleCount: telemetry.cycleCount,
            voltageVolts: telemetry.voltageVolts,
            currentAmps: telemetry.currentAmps,
            systemLoadWatts: systemLoad,
            systemLoadSource: systemLoadSource,
            adapterInputWatts: telemetry.adapterInputWatts
        )
        guard let battery else { return power }

        let current = battery[kIOPSCurrentCapacityKey] as? Double
        let maximum = battery[kIOPSMaxCapacityKey] as? Double
        if let current, let maximum, maximum.isFinite, maximum > 0, (0...maximum).contains(current) {
            power.batteryPercent = current / maximum * 100
        }
        let charging = battery[kIOPSIsChargingKey] as? Bool ?? false
        let minutes = battery[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
        power.isCharging = charging
        power.timeRemainingMinutes = minutes.flatMap { $0 >= 0 ? $0 : nil }
        return power
    }

    private func resetBatteryServices() {
        if probes?.matchBatteryService == nil, batteryService != 0 { IOObjectRelease(batteryService) }
        batteryService = 0
    }

    private func registryProperty(_ service: io_service_t, _ key: CFString) -> Any? {
        IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func sampleBatteryTelemetry() -> PowerUsage {
        if batteryService == 0 {
            if let probes {
                batteryService = probes.matchBatteryService?() ?? 0
            } else {
                batteryService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            }
        }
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

        return PowerUsage(
            isExternalPowerConnected: externalPowerConnected,
            cycleCount: cycleCount,
            voltageVolts: voltage,
            currentAmps: current,
            systemLoadWatts: systemLoad,
            adapterInputWatts: adapterInput
        )
    }

}

nonisolated final class GPUReader {
    private let probes: SystemSampler.Probes?
    private var gpuAcceleratorServices: [io_service_t] = []

    init(probes: SystemSampler.Probes?) { self.probes = probes }

    deinit {
        if probes?.matchGPUServices == nil {
            for service in gpuAcceleratorServices { IOObjectRelease(service) }
        }
    }

    private func registryProperty(_ service: io_service_t, _ key: CFString) -> Any? {
        IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// 在低频外设刷新或当前列表为空时重新枚举：首次失败可自动重试，也能发现后来接入的 eGPU
    private func refreshGPUServices() {
        if let probes {
            if let matched = probes.matchGPUServices?() {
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

    func sample(refresh: Bool) -> GPUUsage {
        if refresh || gpuAcceleratorServices.isEmpty {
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
            if let value = SystemSampler.gpuUtilization(statistics: statistics, agcInfo: agc) {
                utilization = max(utilization ?? 0, value)
            }
        }
        return GPUUsage(utilizationPercent: utilization)
    }

}
