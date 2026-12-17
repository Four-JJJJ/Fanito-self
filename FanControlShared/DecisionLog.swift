import Foundation
import os

nonisolated struct DecisionEvent: Sendable {
    let phase: ControlPhase
    var requestID: UUID?
    var sample: SampleStamp?
    var source: String?
    var rawPercent: Double?
    var limitedPercent: Double?
    var actualRPMs: [Int: Double] = [:]
    var targets: [Int: Float] = [:]
    var modes: [Int: Int] = [:]
    var fault: String?

    static func faultLabel(_ fault: String) -> String {
        switch fault {
        case "pressureUnavailable", "hotspotUnavailable", "heavyPressure", "sustainedPressure", "hotspot":
            return fault
        default:
            let pattern = #"\Afan[0-7]\.(?:stalled|deviation|dataLost|targetRejected|unlocked)\z"#
            return fault.range(of: pattern, options: .regularExpression) == nil ? "other" : fault
        }
    }

    // 服务回执和传感器都不能把任意字符串带进公开报告。
    static func sourceLabel(_ source: String?) -> String {
        guard let source else { return "unavailable" }
        switch source {
        case "maxChip", "cpu", "gpu", "ssd", "battery", "manual",
             "HID MTR", "PMU tdie", "SMC A18 Pro table", "SMC table",
             "Intel SMC core keys", "Intel SMC package keys", "Intel SMC GPU keys",
             "NVMe SMART (internal)", "NVMe SMART (external)", "HID NAND", "SMC TH keys",
             "AppleSmartBattery.Temperature", "AppleSmartBatteryPack.BatteryData.Temperature",
             "AppleSmartBattery.BatteryData.Temperature", "NVMe SMART (unknown)",
             "SMC PSTR", "battery telemetry", "SMC Tg discovery":
            return source
        default:
            return source.range(of: #"\ASMC M[0-9]{1,2} table\z"#, options: .regularExpression) == nil ? "other" : source
        }
    }
}

/// 每个进程独立保留最近的决策，双方记录同一请求号，绝不记录租约。
nonisolated final class DecisionLog: Sendable {
    static let shared = DecisionLog()
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "decisions")

    private enum Kind { case receipt, observation, decision }

    private struct Entry: Sendable {
        let start: TimeInterval
        let signature: String?
        var line: String
        var count = 1
    }

    private struct Ring: Sendable {
        var slots: [Entry?]
        var next = 0
        var recent: [Kind: Int] = [:]
    }

    private let ring: OSAllocatedUnfairLock<Ring>
    private let window: TimeInterval

    init(capacity: Int = 256, window: TimeInterval = 30) {
        ring = OSAllocatedUnfairLock(initialState: Ring(slots: Array(repeating: nil, count: max(capacity, 1))))
        self.window = window
    }

    var lines: [String] {
        let snapshot = ring.withLock { $0 }
        return snapshot.slots.indices.compactMap { index in
            let entry = snapshot.slots[(snapshot.next + index) % snapshot.slots.count]
            return entry.map { "\($0.line) count=\($0.count)" }
        }
    }

    func record(_ event: DecisionEvent, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var fields = ["phase=\(event.phase.rawValue)"]
        if let source = event.source { fields.append("source=\(DecisionEvent.sourceLabel(source))") }
        if let raw = event.rawPercent { fields.append("raw=\(raw)") }
        if let limited = event.limitedPercent { fields.append("limited=\(limited)") }
        if let fault = event.fault { fields.append("fault=\(DecisionEvent.faultLabel(fault))") }
        if !event.targets.isEmpty { fields.append("targets=\(Self.fans(event.targets))") }
        if !event.modes.isEmpty { fields.append("modes=\(Self.fans(event.modes))") }
        let kind: Kind = event.modes.isEmpty && event.targets.isEmpty ? .decision : .observation
        let signature = event.phase == .controlled && event.fault == nil ? fields.joined(separator: " ") : nil
        if !event.actualRPMs.isEmpty { fields.append("actual=\(Self.fans(event.actualRPMs))") }
        append(fields, kind: kind, signature: signature, request: event.requestID, sample: event.sample, at: now)
    }

    func record(_ receipt: ControlReceipt, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        var fields = ["phase=\(receipt.phase.rawValue)", "generation=\(receipt.generation)",
                      "targets=\(Self.fans(receipt.targets))", "modes=\(Self.fans(receipt.modes))",
                      "rollbackFailed=\(receipt.rollbackFailed)"]
        if let rejection = receipt.rejection { fields.append("rejected=\(rejection.rawValue)") }
        if let failure = receipt.failure {
            fields.append("error=\(failure.code.rawValue)")
            if let code = failure.resultCode { fields.append("result=\(code)") }
            if let key = failure.smcKey, key.range(of: #"\A(?:F[0-7](?:Tg|Mn|Mx|Ac|Md|md)|Ftst|FNum|FS! )\z"#,
                                                    options: .regularExpression) != nil {
                fields.append("key=\(key)")
            }
            if let op = failure.operation, ["read", "write"].contains(op) { fields.append("operation=\(op)") }
            if let stage = failure.stage, ["mode", "target", "preflight", "restore"].contains(stage) {
                fields.append("stage=\(stage)")
            }
        }
        if let fault = receipt.fault { fields.append("fault=\(DecisionEvent.faultLabel(fault))") }
        let normal = receipt.phase == .controlled && receipt.failure == nil && receipt.rejection == nil
            && !receipt.rollbackFailed && receipt.fault == nil
        let signature = normal ? fields.joined(separator: " ") : nil
        fields.append("duration=\(receipt.durationMS)ms")
        append(fields, kind: .receipt, signature: signature, request: receipt.requestID, sample: receipt.sample, at: now)
    }

    private static func fans<T>(_ values: [Int: T]) -> String {
        values.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }

    private func append(_ fields: [String], kind: Kind, signature: String?, request: UUID?, sample: SampleStamp?, at now: TimeInterval) {
        var line = String(format: "uptime=%.2f ", now) + fields.joined(separator: " ")
        if let request { line += " request=\(request.uuidString)" }
        if let sample {
            line += " sample=\(sample.epoch)/\(sample.sampleID) age=" + String(format: "%.2f", now - sample.capturedAt)
        }
        let added = ring.withLock { [line] ring in
            // 观测、调速和续约交替出现，按类别合并；失败或状态变化即结束所有窗口。
            if let signature, let last = ring.recent[kind],
               var previous = ring.slots[last], previous.signature == signature,
               now >= previous.start, now - previous.start < window {
                previous.count += 1
                previous.line = line
                ring.slots[last] = previous
                return false
            }
            if signature == nil {
                ring.recent.removeAll(keepingCapacity: true)
            } else {
                ring.recent = ring.recent.filter { $0.value != ring.next }
                ring.recent[kind] = ring.next
            }
            ring.slots[ring.next] = Entry(start: now, signature: signature, line: line)
            ring.next = (ring.next + 1) % ring.slots.count
            return true
        }
        if added { Self.log.info("\(line, privacy: .public)") }
    }
}
