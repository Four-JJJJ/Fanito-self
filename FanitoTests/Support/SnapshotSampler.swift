@testable import Fanito

/// 固定快照测试没有外设异步阶段，热帧与完整读数同时到达。
protocol SnapshotSampler: SystemSampling {
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool
    ) async -> SystemSnapshot
}

extension SnapshotSampler {
    func sample(
        forceSlowMetrics: Bool, livePower: Bool, controlOnly: Bool, afterWake: Bool, recheckVolume: Bool,
        demand: SamplingDemand, onThermal: (nonisolated(nonsending) @Sendable (SystemSnapshot) async -> Void)?
    ) async -> SystemSnapshot {
        let snapshot = await sample(forceSlowMetrics: forceSlowMetrics, livePower: livePower,
                                    controlOnly: controlOnly, afterWake: afterWake, recheckVolume: recheckVolume)
        await onThermal?(snapshot)
        return snapshot
    }
}
