import Darwin
import Foundation
import IOKit

/// 用私有的 IOReport 读各 CPU 簇的实际频率：订阅「CPU Complex Performance States」，
/// 两次采样之间各档位的驻留时间按 pmgr 频率表加权平均。档位数和频率表对不上的簇不给数，不猜
nonisolated final class CPUFrequencyReader {
    private let api: IOReportAPI
    private let session: IOReportSession
    private let names: Set<String>
    private var previous: CFDictionary?
    /// 每个簇选中的频率表；值为 nil 表示所有候选表都对不上
    private var tables: [String: [Double]?] = [:]
    private var lastValues: [String: CPUFrequency.Cluster] = [:]

    /// names 是要读的簇名（HostDetails.coreClusters 里的值）；IOReport 加载或订阅失败返回 nil
    init?(names: Set<String>) {
        guard !names.isEmpty, let api = IOReportAPI.shared,
              let group = api.copyChannels("CPU Stats" as CFString, "CPU Complex Performance States" as CFString, 0, 0, 0)?
                .takeRetainedValue(),
              let mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, group)
        else { return nil }
        guard let session = IOReportSession(create: { api.createSubscription(nil, mutable, &$0, 0, nil) }) else { return nil }
        self.api = api
        self.session = session
        self.names = names
    }

    /// 第一次调用只记样本，返回 nil；之后返回上次调用以来的平均频率
    func read() -> CPUFrequency? {
        guard let current = api.createSamples(session.subscription, session.channels, nil)?.takeRetainedValue() else { return nil }
        defer { previous = current }
        guard let previous,
              let delta = api.createDelta(previous, current, nil)?.takeRetainedValue(),
              let items = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary]
        else { return nil }

        var readings: [String: Reading] = [:]
        for item in items {
            let channel = item as CFDictionary
            guard let name = api.channelName(channel)?.takeUnretainedValue() as String?, names.contains(name) else { continue }
            let states = (0..<api.stateCount(channel)).map { index in
                (name: api.stateName(channel, index)?.takeUnretainedValue() as String? ?? "", residency: api.stateResidency(channel, index))
            }
            if tables[name] == nil {
                let activeCount = states.filter { !Self.isIdle($0.name) }.count
                // 对不上也要记成 nil，不然每次采样都重新读 pmgr
                tables.updateValue(Self.tableCandidates(for: name).lazy.map(Self.table).first { $0.count == activeCount }, forKey: name)
            }
            guard let table = tables[name] ?? nil, let result = Self.average(states: states, table: table) else { continue }
            readings[name] = Reading(megahertz: result.megahertz, maxMegahertz: table.max() ?? 0, activeResidency: result.activeResidency)
        }
        lastValues = Self.settle(previous: lastValues, readings: readings)
        return lastValues.isEmpty ? nil : CPUFrequency(clusters: lastValues)
    }

    // MARK: - 纯计算，单元测试直接调

    struct Reading {
        /// 整段空闲时为 nil
        let megahertz: Double?
        let maxMegahertz: Double
        let activeResidency: Double
    }

    /// 只留这一轮读到的簇：整段空闲的沿用上一次的频率、权重归零，没读到的簇不带旧值
    static func settle(previous: [String: CPUFrequency.Cluster], readings: [String: Reading]) -> [String: CPUFrequency.Cluster] {
        var next: [String: CPUFrequency.Cluster] = [:]
        for (name, reading) in readings {
            if let megahertz = reading.megahertz {
                next[name] = .init(megahertz: megahertz, maxMegahertz: reading.maxMegahertz, activeResidency: reading.activeResidency)
            } else if let last = previous[name] {
                next[name] = .init(megahertz: last.megahertz, maxMegahertz: last.maxMegahertz, activeResidency: 0)
            }
        }
        return next
    }

    static func isIdle(_ state: String) -> Bool {
        state == "IDLE" || state == "DOWN" || state == "OFF"
    }

    /// 不空闲的档位按顺序对应频率表。档位数和表长不同返回 nil；整段空闲时 megahertz 为 nil
    static func average(states: [(name: String, residency: Int64)], table: [Double]) -> (megahertz: Double?, activeResidency: Double)? {
        let active = states.filter { !isIdle($0.name) }
        guard !table.isEmpty, active.count == table.count else { return nil }
        let total = active.reduce(0.0) { $0 + Double(max(0, $1.residency)) }
        guard total > 0 else { return (nil, 0) }
        let weighted = zip(active, table).reduce(0.0) { $0 + Double(max(0, $1.0.residency)) * $1.1 }
        return (weighted / total, total)
    }

    /// pmgr 的频率表是小端 (频率, 电压) u32 对。M1–M3 的频率单位是 Hz，M4 起是 kHz，按数量级换算成 MHz
    static func megahertz(fromTable data: Data) -> [Double] {
        let raw = stride(from: 0, to: data.count - data.count % 8, by: 8).map { offset in
            data[data.startIndex + offset..<data.startIndex + offset + 4].enumerated()
                .reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        }
        let peak = raw.max() ?? 0
        let divisor: Double = peak >= 100_000_000 ? 1_000_000 : peak >= 100_000 ? 1_000 : 1
        return raw.map { Double($0) / divisor }
    }

    /// M1–M4 的 E、P 簇是 1、5 号表，M5 起的候选表号未经真机核实。
    static func tableCandidates(for cluster: String) -> [String] {
        switch cluster.first {
        case "E": ["voltage-states1-sram", "voltage-states9-sram"]
        case "P": ["voltage-states5-sram"]
        case "M": ["voltage-states22-sram", "voltage-states23-sram"]
        default: []
        }
    }

    /// 设备树每颗核有 cluster-type（E、P、M）和全局 cluster-id。同类簇按 cluster-id 排序，
    /// 第 0 个叫 ECPU / PCPU，之后叫 PCPU1、PCPU2……与 IOReport 的簇名一致
    static func clusterNames(cores: [(logicalID: Int, type: UInt8, clusterID: Int)]) -> [Int: String] {
        let ranks = Dictionary(grouping: cores) { $0.type }.mapValues { group in
            Dictionary(uniqueKeysWithValues: Set(group.map { $0.clusterID }).sorted().enumerated().map { ($1, $0) })
        }
        return Dictionary(uniqueKeysWithValues: cores.compactMap { core in
            guard let rank = ranks[core.type]?[core.clusterID] else { return nil }
            return (core.logicalID, "\(Character(UnicodeScalar(core.type)))CPU\(rank == 0 ? "" : String(rank))")
        })
    }

    private static func table(_ key: String) -> [Double] {
        let pmgr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"))
        guard pmgr != 0 else { return [] }
        defer { IOObjectRelease(pmgr) }
        guard let data = IORegistryEntryCreateCFProperty(pmgr, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return [] }
        return megahertz(fromTable: data)
    }
}

nonisolated final class IOReportSession {
    let subscription: CFTypeRef
    let channels: CFMutableDictionary

    init?(create: (inout Unmanaged<CFMutableDictionary>?) -> Unmanaged<CFTypeRef>?) {
        // 两个 Create 输出独立转交 ARC，避免一边失败时短路漏掉另一边。
        var output: Unmanaged<CFMutableDictionary>?
        let subscription = create(&output)?.takeRetainedValue()
        let channels = output?.takeRetainedValue()
        guard let subscription, let channels else { return nil }
        self.subscription = subscription
        self.channels = channels
    }
}

/// IOReport 在系统的动态库缓存里，按名字取函数；任一个缺失就整体不可用
nonisolated private struct IOReportAPI {
    typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    typealias CreateSubscription = @convention(c) (
        UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?
    ) -> Unmanaged<CFTypeRef>?
    typealias CreateSamples = @convention(c) (CFTypeRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias CreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias ChannelName = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    typealias StateCount = @convention(c) (CFDictionary) -> Int32
    typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    typealias StateResidency = @convention(c) (CFDictionary, Int32) -> Int64

    let copyChannels: CopyChannels
    let createSubscription: CreateSubscription
    let createSamples: CreateSamples
    let createDelta: CreateDelta
    let channelName: ChannelName
    let stateCount: StateCount
    let stateName: StateName
    let stateResidency: StateResidency

    static let shared: IOReportAPI? = {
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func load<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: type) }
        }
        guard let copyChannels = load("IOReportCopyChannelsInGroup", as: CopyChannels.self),
              let createSubscription = load("IOReportCreateSubscription", as: CreateSubscription.self),
              let createSamples = load("IOReportCreateSamples", as: CreateSamples.self),
              let createDelta = load("IOReportCreateSamplesDelta", as: CreateDelta.self),
              let channelName = load("IOReportChannelGetChannelName", as: ChannelName.self),
              let stateCount = load("IOReportStateGetCount", as: StateCount.self),
              let stateName = load("IOReportStateGetNameForIndex", as: StateName.self),
              let stateResidency = load("IOReportStateGetResidency", as: StateResidency.self)
        else {
            dlclose(handle)
            return nil
        }
        return IOReportAPI(
            copyChannels: copyChannels, createSubscription: createSubscription, createSamples: createSamples,
            createDelta: createDelta, channelName: channelName, stateCount: stateCount,
            stateName: stateName, stateResidency: stateResidency
        )
    }()
}
