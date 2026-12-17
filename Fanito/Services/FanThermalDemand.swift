import Foundation
import os

/// 风扇控制对采样频率与状态字段的需求。采样器每次采样时读它：
/// 面板关着时 CPU / GPU / 电池温度默认每 60 秒才读一次，SSD 每 5 分钟，
/// 手动和预设模式下这样无法及时续约，所以只在需要时加快；纯监控自动模式下也不必每次都读模式键和 Ftst。
nonisolated enum FanThermalDemand {
    struct Demand: Equatable, Sendable {
        /// 控制中：CPU / GPU / 电池温度要跟上曲线的评估节奏。
        var needsLiveChipTemperature = false
        /// 曲线的温度来源是 SSD。
        var needsLiveSSDTemperature = false
        /// 正在控制、正在交还，或上次运行可能留有手动状态：每次都要读 Ftst 和 F%dmd 供对账。
        var needsFanControlState = false
    }

    private static let storage = OSAllocatedUnfairLock(initialState: Demand())

    static var current: Demand { storage.withLock { $0 } }

    static func set(_ demand: Demand) {
        storage.withLock { $0 = demand }
    }

    /// 预设模式下芯片温度的读取间隔，和曲线评估间隔一致。
    static let liveChipInterval: TimeInterval = FanCurveControlTarget.stepInterval
    /// 预设模式下 SSD 温度的读取间隔：SSD 升温慢，不必每次都读。
    static let liveSSDInterval: TimeInterval = 4
}
