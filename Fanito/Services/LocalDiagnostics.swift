import Foundation
import MetricKit
import os

nonisolated struct MainThreadProbe {
    private var sentAt: TimeInterval?
    private var reported = false

    mutating func tick(at now: TimeInterval) -> (sendPing: Bool, stall: TimeInterval?) {
        guard let sentAt else {
            self.sentAt = now
            return (true, nil)
        }
        guard !reported, now - sentAt > 2 else { return (false, nil) }
        reported = true
        return (false, now - sentAt)
    }

    @discardableResult
    mutating func acknowledge(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        defer {
            sentAt = nil
            reported = false
        }
        guard let sentAt, !reported, now - sentAt > 2 else { return nil }
        return now - sentAt
    }
}

/// 只存数值，不保存系统载荷中的路径、堆栈字符串或异常说明。
nonisolated struct DiagnosticArchive: Sendable {
    enum Entry: Codable, Equatable, Sendable {
        case crash(signal: Int?, exception: Int?)
        case hang(Double)
        case cpu(seconds: Double, sampled: Double)
        case stall(Double)

        var summary: String {
            switch self {
            case let .crash(signal, exception):
                "Crash signal=\(signal.map(String.init) ?? "?") exception=\(exception.map(String.init) ?? "?")"
            case .hang(let seconds): "Hang duration=\(seconds)s"
            case let .cpu(seconds, sampled): "CPU exception cpu=\(seconds)s sampled=\(sampled)s"
            case .stall(let seconds): "Main thread unresponsive for at least \(seconds)s"
            }
        }
    }

    private struct Record: Codable {
        let time: Date
        let event: Entry
    }

    static let local = DiagnosticArchive(
        url: URL.applicationSupportDirectory.appending(path: "Fanito/diagnostics.json")
    )
    let url: URL
    var limit = 64

    private var records: [Record] {
        guard let data = try? Data(contentsOf: url),
              let result = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return Array(result.suffix(limit))
    }

    var entries: [Entry] { records.map(\.event) }
    var lines: [String] { records.map { "\($0.time.ISO8601Format()) \($0.event.summary)" } }

    /// 写入都由同一个串行队列发起，命令行导出可同时读取上一次完整快照。
    func append(_ events: [Entry]) {
        guard !events.isEmpty else { return }
        let now = Date()
        let next = (records + events.map { Record(time: now, event: $0) }).suffix(limit)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(next)).write(to: url, options: .atomic)
        } catch {
            LocalDiagnostics.log.error("Cannot save local diagnostics: \((error as NSError).code)")
        }
    }
}

@MainActor
final class LocalDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = LocalDiagnostics()
    fileprivate nonisolated static let log = Logger(subsystem: FanitoService.appBundleID, category: "diagnostics")
    private nonisolated static let writer = DispatchQueue(label: "com.seaony.Fanito.diagnostics", qos: .utility)
    private var timer: DispatchSourceTimer?

    func start() {
        guard timer == nil else { return }
        MXMetricManager.shared.add(self)
        let probe = OSAllocatedUnfairLock(initialState: MainThreadProbe())
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler {
            let result = probe.withLock { $0.tick(at: ProcessInfo.processInfo.systemUptime) }
            if result.sendPing {
                DispatchQueue.main.async {
                    if let stall = probe.withLock({ $0.acknowledge() }) { Self.saveStall(stall) }
                }
            }
            if let stall = result.stall { Self.saveStall(stall) }
        }
        self.timer = timer
        timer.resume()
    }

    private nonisolated static func saveStall(_ duration: TimeInterval) {
        log.error("Main thread unresponsive for at least \(duration) seconds")
        writer.async { DiagnosticArchive.local.append([.stall(duration)]) }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        MXMetricManager.shared.remove(self)
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            var events: [DiagnosticArchive.Entry] = []
            for crash in payload.crashDiagnostics ?? [] {
                events.append(.crash(signal: crash.signal?.intValue, exception: crash.exceptionType?.intValue))
            }
            for hang in payload.hangDiagnostics ?? [] {
                events.append(.hang(hang.hangDuration.converted(to: .seconds).value))
            }
            for cpu in payload.cpuExceptionDiagnostics ?? [] {
                events.append(.cpu(seconds: cpu.totalCPUTime.converted(to: .seconds).value,
                                   sampled: cpu.totalSampledTime.converted(to: .seconds).value))
            }
            Self.writer.async { [events] in DiagnosticArchive.local.append(events) }
        }
    }
}
