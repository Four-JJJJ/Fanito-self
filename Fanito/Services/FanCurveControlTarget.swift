import Foundation

/// 预设（曲线）模式下，由曲线和「上一次实际写入的百分比」算出下一个目标。
/// 滞后和步长限制是为了不让风扇在拐点附近来回抖，都是内部常量，不进界面。
enum FanCurveControlTarget {
    /// 采样中断后最多按一个节拍计算步长。
    nonisolated static let stepInterval: TimeInterval = 2
    /// 下降沿滞后：降速时把温度加上这么多度再查曲线。
    nonisolated static let hysteresisCelsius = 2.0
    private static let risePerSecond = 10.0
    private static let fallPerSecond = 2.5
    /// 变化小于这个百分点就不重写 SMC。
    nonisolated static let deadbandPercent = 2.0
    /// 吸收浮点误差，避免刚好一个步长的变化被死区吞掉。
    private nonisolated static let roundingTolerance = 1e-6

    /// 下一个目标百分比。`force`（切换模式、改曲线、唤醒后）跳过滞后和步长限制。
    static func percent(
        profile: FanCurveProfile,
        temperature: Double,
        previous: Double?,
        force: Bool,
        elapsed: TimeInterval = stepInterval,
        overheating: Bool = false
    ) -> Double {
        let normal = profile.percent(at: temperature)
        guard !force, let previous else { return normal }
        if overheating && normal > previous { return normal }

        // 降温时向上偏移查表，不能因滞后反而升速。
        let hysteresisAdjusted: Double
        if normal < previous, hysteresisCelsius > 0 {
            hysteresisAdjusted = min(profile.percent(at: temperature + hysteresisCelsius), previous)
        } else {
            hysteresisAdjusted = normal
        }

        let seconds = min(max(elapsed, 0), stepInterval)
        let clamped = min(max(hysteresisAdjusted, previous - fallPerSecond * seconds),
                          previous + risePerSecond * seconds)
        // 已经在误差范围内就直接取目标，多步下降时不会在到底前留一小截余量。
        if abs(hysteresisAdjusted - clamped) <= roundingTolerance {
            return hysteresisAdjusted
        }
        return clamped
    }

    /// 温度保持不变时，从 `previous` 按日常调速一步步走，最后会停下的百分比（滞后、步长和死区都算上）。
    /// 设置里的曲线编辑器用它显示「正在升到 / 降到」。
    static func settledPercent(
        profile: FanCurveProfile, temperature: Double, from previous: Double, overheating: Bool = false
    ) -> Double {
        var current = previous
        // 最慢的降速从 100 到 0 需要 20 步。
        for _ in 0..<32 {
            let next = percent(profile: profile, temperature: temperature, previous: current,
                               force: false, overheating: overheating)
            guard shouldApply(target: next, previous: current, profile: profile,
                              force: false, overheating: overheating) else { break }
            current = next
        }
        return current
    }

    /// 是否需要把目标写进 SMC：死区内的抖动不写，但到达曲线最低 / 最高点一定要写。
    static func shouldApply(
        target: Double,
        previous: Double?,
        profile: FanCurveProfile,
        force: Bool,
        overheating: Bool = false
    ) -> Bool {
        if force { return true }
        guard let previous else { return true }
        if target == previous { return false }
        if overheating && target > previous { return true }
        let lower = profile.points.map(\.percent).min() ?? FanCurveProfile.minimumPercent
        let upper = profile.points.map(\.percent).max() ?? FanCurveProfile.maximumPercent
        let reachesFloor = target <= lower && previous > lower
        let reachesCeiling = target >= upper && previous < upper
        if reachesFloor || reachesCeiling { return true }
        return abs(target - previous) >= max(deadbandPercent - roundingTolerance, 0)
    }
}
