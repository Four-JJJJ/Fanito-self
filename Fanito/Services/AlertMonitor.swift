import Foundation
import os
import UserNotifications

private nonisolated final class AlertNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await AlertMonitor.handleAction(response.actionIdentifier)
    }
}

@MainActor
final class AlertMonitor {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "alerts")
    private static let notificationDelegate = AlertNotificationDelegate()
    static let thresholdRange = 20.0...100.0
    static var onOpenPanel: (() -> Void)?

    static func handleAction(_ action: String) {
        if action == UNNotificationDefaultActionIdentifier { onOpenPanel?() }
    }

    private enum Metric: String {
        case cpu, memory, temperature, disk

        var title: String {
            switch self {
            case .cpu: FanitoLocalization.string("CPU usage is high")
            case .memory: FanitoLocalization.string("Memory usage is high")
            case .temperature: FanitoLocalization.string("CPU temperature is high")
            case .disk: FanitoLocalization.string("System disk is nearly full")
            }
        }
    }

    /// 投递过程中仍可能收到新的采样，分别记录连续观测和投递进度。
    private struct Window {
        enum Trend {
            case normal, exceeded(since: TimeInterval), recovering(since: TimeInterval)
        }
        enum Delivery {
            case ready, submitting(UUID), notified(at: TimeInterval)
        }
        var trend = Trend.normal
        var delivery = Delivery.ready
        var lastCapture: TimeInterval?
        var lastStamp: SampleStamp?

        var needsRefresh: Bool {
            switch (trend, delivery) {
            case (.exceeded, .ready), (.recovering, .notified): true
            default: false
            }
        }

        mutating func shouldSubmit(
            _ value: Double?, threshold: Double, capturedAt: TimeInterval, stamp: SampleStamp?,
            now: TimeInterval, repeats: Bool
        ) -> Bool {
            if let stamp, let lastStamp {
                if stamp.epoch < lastStamp.epoch ||
                    (stamp.epoch == lastStamp.epoch && stamp.sampleID <= lastStamp.sampleID) { return false }
                if stamp.epoch != lastStamp.epoch { trend = .normal }
            }
            if let stamp { lastStamp = stamp }
            guard (0...15).contains(now - capturedAt), let value, value.isFinite else {
                // 缺测会打断连续越线或恢复，但不能当作指标已经恢复。
                trend = .normal
                return false
            }
            if let lastCapture, capturedAt <= lastCapture { return false }
            lastCapture = capturedAt
            guard value >= threshold else {
                if case .ready = delivery {
                    trend = .normal
                } else if value < threshold - 2 {
                    if case let .recovering(since) = trend {
                        if capturedAt - since >= 30 {
                            trend = .normal
                            delivery = .ready
                        }
                    } else {
                        trend = .recovering(since: capturedAt)
                    }
                } else {
                    trend = .normal
                }
                return false
            }

            guard case let .exceeded(since) = trend else {
                trend = .exceeded(since: capturedAt)
                return false
            }
            guard capturedAt - since >= 30 else { return false }
            switch delivery {
            case .ready: return true
            case .submitting: return false
            case let .notified(at): return repeats && now - at >= 300
            }
        }
    }

    private let defaults: UserDefaults
    private let submit: (UNNotificationRequest, @escaping @MainActor (Bool) -> Void) -> Void
    private var windows: [Metric: Window] = [:]
    var needsTemperatureRefresh: Bool { windows[.temperature]?.needsRefresh == true }
    var needsVolumeRefresh: Bool { windows[.disk]?.needsRefresh == true }

    private var alertsEnabled = false
    private var repeatAlerts = false
    private var alertSounds = true
    private var thresholds: [Metric: Double] = [:]
    private var defaultsObserver: NSObjectProtocol?

    convenience init(defaults: UserDefaults = .standard, send: ((UNNotificationRequest) -> Void)? = nil) {
        if let send {
            self.init(defaults: defaults, submit: { request, reply in
                send(request)
                reply(true)
            })
        } else {
            let center = UNUserNotificationCenter.current()
            center.delegate = Self.notificationDelegate
            self.init(defaults: defaults, submit: { request, reply in
                Task { @MainActor in
                    do {
                        try await center.add(request)
                        reply(true)
                    } catch {
                        Self.log.error("Alert submission failed: \((error as NSError).code)")
                        reply(false)
                    }
                }
            })
        }
    }

    init(defaults: UserDefaults, submit: @escaping (UNNotificationRequest, @escaping @MainActor (Bool) -> Void) -> Void) {
        self.defaults = defaults
        self.submit = submit
        reloadPreferences()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadPreferences() }
        }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    private func reloadPreferences() {
        alertsEnabled = defaults.bool(forKey: PreferenceKey.notificationAlerts)
        if !alertsEnabled { resetAfterSleep() }
        repeatAlerts = defaults.bool(forKey: PreferenceKey.repeatAlerts)
        alertSounds = defaults.object(forKey: PreferenceKey.alertSounds) as? Bool ?? true
        let updated: [Metric: Double] = [
            .cpu: Self.threshold(in: defaults, key: PreferenceKey.cpuAlertThreshold, fallback: 85),
            .memory: Self.threshold(in: defaults, key: PreferenceKey.memoryAlertThreshold, fallback: 90),
            .temperature: Self.threshold(in: defaults, key: PreferenceKey.temperatureAlertThreshold, fallback: 80),
            .disk: Self.threshold(in: defaults, key: PreferenceKey.diskAlertThreshold, fallback: 90)
        ]
        for (metric, value) in updated where thresholds[metric] != value { windows[metric] = nil }
        thresholds = updated
    }

    static func threshold(in defaults: UserDefaults, key: String, fallback: Double) -> Double {
        let value = defaults.double(forKey: key)
        guard value.isFinite, value != 0 else { return fallback }
        return min(max(value, thresholdRange.lowerBound), thresholdRange.upperBound)
    }

    /// 温度统一就近取整；百分比统一向下取整，以免 89.8% 看起来达到 90%。
    static func digits(_ value: Double, temperatureUnit: TemperatureUnit?) -> String? {
        let rounded = temperatureUnit?.display(value).rounded() ?? value.rounded(.down)
        return Int(exactly: rounded)?.formatted(.number.grouping(.never).locale(FanitoLocalization.currentLanguage.locale))
    }

    func resetAfterSleep() {
        windows.removeAll()
    }

    func evaluate(_ snapshot: SystemSnapshot, now: TimeInterval) {
        guard alertsEnabled else { return }
        if snapshot.didSampleCPU {
            let usage = snapshot.cpu.isAvailable ? snapshot.cpu.total : nil
            evaluate(.cpu, value: usage, capturedAt: snapshot.sampledAt, now: now)
        }
        if snapshot.didSampleMemory {
            let used = snapshot.memory.totalBytes > 0 ? snapshot.memory.usedPercent : nil
            evaluate(.memory, value: used, capturedAt: snapshot.sampledAt, now: now)
        }
        evaluateTemperature(snapshot, now: now)
        if snapshot.didSampleVolume {
            let root = snapshot.volumes.first { $0.mountPath == "/" && $0.totalBytes > 0 }
            evaluate(.disk, value: root?.usedPercent, capturedAt: snapshot.sampledAt, now: now)
        }
    }

    func evaluateTemperature(_ snapshot: SystemSnapshot, now: TimeInterval) {
        guard alertsEnabled, snapshot.didSampleChip else { return }
        guard let frame = snapshot.thermalFrame, let cpu = frame.cpu,
              cpu.stamp.epoch == frame.stamp.epoch, cpu.quality != .stale else {
            evaluate(.temperature, value: nil, capturedAt: snapshot.sampledAt, now: now)
            return
        }
        evaluate(.temperature, value: cpu.value, capturedAt: cpu.stamp.capturedAt, stamp: cpu.stamp, now: now)
    }

    private func evaluate(
        _ metric: Metric, value: Double?, capturedAt: TimeInterval, stamp: SampleStamp? = nil, now: TimeInterval
    ) {
        guard let threshold = thresholds[metric],
              windows[metric, default: Window()].shouldSubmit(
                  value, threshold: threshold, capturedAt: capturedAt, stamp: stamp, now: now, repeats: repeatAlerts
              ), let value else { return }
        let temperatureUnit = metric == .temperature ? TemperatureUnit.read(from: defaults) : nil
        let unit = temperatureUnit?.symbol ?? "%"
        guard let reading = Self.digits(value, temperatureUnit: temperatureUnit),
              let limit = Self.digits(threshold, temperatureUnit: temperatureUnit) else { return }
        let content = UNMutableNotificationContent()
        content.title = metric.title
        content.body = FanitoLocalization.format(
            "Now at %@%@; the configured threshold is %@%@.", reading, unit, limit, unit
        )
        if alertSounds { content.sound = .default }
        let request = UNNotificationRequest(identifier: "fanito.\(metric.rawValue).threshold", content: content, trigger: nil)
        let attempt = UUID()
        let previous = windows[metric]?.delivery ?? .ready
        windows[metric]?.delivery = .submitting(attempt)
        submit(request) { [weak self] success in
            // 睡眠、改阈值或关闭提醒后，旧投递的回执不能改写新一轮状态。
            guard let self, case .submitting(attempt) = self.windows[metric]?.delivery else { return }
            self.windows[metric]?.delivery = success ? .notified(at: now) : previous
        }
    }

    /// 安全故障由服务确认，不等指标阈值窗口，也不申请新的系统权限。
    func notifyFanFault() {
        let content = UNMutableNotificationContent()
        content.title = FanitoLocalization.string("Fan fault detected")
        content.body = FanitoLocalization.string("Fan control was interrupted. Open Fanito to check the fans.")
        if alertSounds { content.sound = .default }
        submit(UNNotificationRequest(identifier: "fanito.fan.fault", content: content, trigger: nil)) { _ in }
    }
}
