import Foundation

/// 菜单栏读数的稳定层：每 5 秒取这段采样的平均，和已显示的值差不到死区就不动；读不到立刻清掉，
/// 显示层照样显示「—」。只影响菜单栏，面板、历史曲线、风扇控制和提醒仍用原始采样。
struct MenuBarSteadyReadings {
    static let window: TimeInterval = 5

    private enum Key: Hashable {
        case cpu, gpu, power, cpuTemperature, gpuTemperature, download, upload, read, write, fan(Int)
    }

    private struct Channel {
        var shown: Double?
        var sum: Double = 0
        var count = 0
        var openedAt: TimeInterval = 0

        /// 第一个读数立刻显示；之后攒满一个窗口取平均，差不到死区就沿用已显示的值。
        mutating func value(_ raw: Double?, at now: TimeInterval, deadband: (Double) -> Double) -> Double? {
            guard let raw else {
                self = Channel()
                return nil
            }
            guard let current = shown else {
                shown = raw
                openedAt = now
                return raw
            }
            sum += raw
            count += 1
            guard now - openedAt >= MenuBarSteadyReadings.window else { return current }
            let mean = sum / Double(count)
            sum = 0
            count = 0
            openedAt = now
            if abs(mean - current) >= deadband(current) { shown = mean }
            return shown
        }
    }

    private var channels: [Key: Channel] = [:]
    private var last: (at: TimeInterval, snapshot: SystemSnapshot)?

    /// 换入稳定读数的快照。读不到的项原样返回，由显示层按「—」处理。
    /// 同一份快照重复送入（如偏好变化触发的刷新）不再计入窗口。
    mutating func stabilized(_ raw: SystemSnapshot) -> SystemSnapshot {
        if let last, last.at == raw.sampledAt { return last.snapshot }
        let out = stabilizedOnce(raw)
        last = (raw.sampledAt, out)
        return out
    }

    private mutating func stabilizedOnce(_ raw: SystemSnapshot) -> SystemSnapshot {
        var out = raw
        let now = raw.sampledAt
        out.cpu.total = steady(.cpu, raw.didSampleCPU && raw.cpu.isAvailable ? raw.cpu.total : nil,
                               at: now, deadband: Self.absolute(3)) ?? raw.cpu.total
        out.gpu.utilizationPercent = steady(.gpu, raw.gpu.utilizationPercent, at: now, deadband: Self.absolute(3))
        out.power.systemLoadWatts = steady(.power, raw.power.systemLoadWatts, at: now, deadband: Self.absolute(2))
        out.power.cpuTemperatureCelsius = steady(.cpuTemperature, raw.power.cpuTemperatureCelsius,
                                                 at: now, deadband: Self.absolute(1))
        out.power.gpuTemperatureCelsius = steady(.gpuTemperature, raw.power.gpuTemperatureCelsius,
                                                 at: now, deadband: Self.absolute(1))
        // 速率按比例留死区，空闲时的零星字节不显示。
        let download = raw.network.isAvailable ? raw.network.downloadBytesPerSecond : nil
        let upload = raw.network.isAvailable ? raw.network.uploadBytesPerSecond : nil
        out.network.downloadBytesPerSecond = steady(.download, download, at: now, deadband: Self.relative)
            ?? raw.network.downloadBytesPerSecond
        out.network.uploadBytesPerSecond = steady(.upload, upload, at: now, deadband: Self.relative)
            ?? raw.network.uploadBytesPerSecond
        let read = raw.diskActivity.hasReadRate ? raw.diskActivity.readBytesPerSecond : nil
        let write = raw.diskActivity.hasWriteRate ? raw.diskActivity.writeBytesPerSecond : nil
        out.diskActivity.readBytesPerSecond = steady(.read, read, at: now, deadband: Self.relative)
            ?? raw.diskActivity.readBytesPerSecond
        out.diskActivity.writeBytesPerSecond = steady(.write, write, at: now, deadband: Self.relative)
            ?? raw.diskActivity.writeBytesPerSecond
        out.power.fans = raw.power.fans.map { fan in
            let rpm = steady(.fan(fan.index), fan.revolutionsPerMinute, at: now, deadband: Self.absolute(20))
            guard let rpm, rpm != fan.revolutionsPerMinute else { return fan }
            return FanUsage(index: fan.index, name: fan.name, revolutionsPerMinute: rpm, minimumRPM: fan.minimumRPM,
                            maximumRPM: fan.maximumRPM, targetRPM: fan.targetRPM, isManual: fan.isManual)
        }
        return out
    }

    private static func absolute(_ step: Double) -> (Double) -> Double {
        { _ in step }
    }

    /// 速率按比例留死区，空闲时的零星字节不显示。
    private static func relative(shown: Double) -> Double { max(1_000, shown * 0.1) }

    private mutating func steady(_ key: Key, _ raw: Double?, at now: TimeInterval,
                                 deadband: (Double) -> Double) -> Double? {
        var channel = channels[key] ?? Channel()
        let value = channel.value(raw, at: now, deadband: deadband)
        channels[key] = channel
        return value
    }
}
