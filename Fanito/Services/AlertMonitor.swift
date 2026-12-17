import Foundation
import os
import UserNotifications

/// 前台时系统默认不弹横幅也不响，必须由代理明确放行。
private final class AlertNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}

@MainActor
final class AlertMonitor {
    private static let log = Logger(subsystem: FanitoService.appBundleID, category: "alerts")
    private static let notificationDelegate = AlertNotificationDelegate()
    /// 告警阈值设置页允许的范围
    static let thresholdRange = 20.0...100.0
    private static let sustainInterval: TimeInterval = 30
    private let defaults: UserDefaults
    private let send: (UNNotificationRequest) -> Void
    private var lastNotification: [String: TimeInterval] = [:]
    private var exceededSince: [String: TimeInterval] = [:]

    /// 只在确认持续越线期间加快复查，避免长期高占用让采样一直提频。
    var needsTemperatureRefresh: Bool { exceededSince["temperature"] != nil && lastNotification["temperature"] == nil }
    var needsVolumeRefresh: Bool { exceededSince["disk"] != nil && lastNotification["disk"] == nil }

    private var alertsEnabled = false
    private var repeatAlerts = false
    private var alertSounds = true
    private var cpuThreshold = 85.0 {
        didSet { if cpuThreshold != oldValue { reset("cpu") } }
    }
    private var memoryThreshold = 90.0 {
        didSet { if memoryThreshold != oldValue { reset("memory") } }
    }
    private var temperatureThreshold = 80.0 {
        didSet { if temperatureThreshold != oldValue { reset("temperature") } }
    }
    private var diskThreshold = 90.0 {
        didSet { if diskThreshold != oldValue { reset("disk") } }
    }
    private var defaultsObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        send: ((UNNotificationRequest) -> Void)? = nil
    ) {
        self.defaults = defaults
        if let send {
            self.send = send
        } else {
            // 只有真正走系统通知时才接管代理，测试注入 send 时不碰通知中心
            let center = UNUserNotificationCenter.current()
            center.delegate = Self.notificationDelegate
            self.send = { request in
                center.add(request) { error in
                    if let error {
                        Self.log.error("Alert notification not delivered: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
        reloadPreferences()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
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
        alertSounds = defaults.object(forKey: PreferenceKey.alertSounds) == nil
            ? true : defaults.bool(forKey: PreferenceKey.alertSounds)
        cpuThreshold = threshold(PreferenceKey.cpuAlertThreshold, default: 85)
        memoryThreshold = threshold(PreferenceKey.memoryAlertThreshold, default: 90)
        temperatureThreshold = threshold(PreferenceKey.temperatureAlertThreshold, default: 80)
        diskThreshold = threshold(PreferenceKey.diskAlertThreshold, default: 90)
    }

    /// 0、NaN、无穷视为没设；其余钳制到设置页的 20–100。
    private func threshold(_ key: String, default fallback: Double) -> Double {
        let value = defaults.double(forKey: key)
        guard value.isFinite, value != 0 else { return fallback }
        return min(max(value, Self.thresholdRange.lowerBound), Self.thresholdRange.upperBound)
    }

    func resetAfterSleep() {
        lastNotification.removeAll()
        exceededSince.removeAll()
    }

    func evaluate(_ snapshot: SystemSnapshot, now: TimeInterval) {
        guard alertsEnabled else { return }

        evaluate(
            id: "cpu",
            titleKey: "CPU usage is high",
            value: snapshot.cpu.total,
            threshold: cpuThreshold,
            now: now
        )
        evaluate(
            id: "memory",
            titleKey: "Memory usage is high",
            value: snapshot.memory.usedPercent,
            threshold: memoryThreshold,
            now: now
        )
        evaluateTemperature(snapshot, now: now)
        if snapshot.didSampleVolume {
            evaluate(
                id: "disk",
                titleKey: "System disk is nearly full",
                value: snapshot.volumes.first { $0.mountPath == "/" }?.usedPercent,
                threshold: diskThreshold,
                now: now
            )
        }
    }

    /// 温控单独补采时只检查温度，快照缓存不能证明读数持续越线。
    func evaluateTemperature(_ snapshot: SystemSnapshot, now: TimeInterval) {
        guard alertsEnabled, snapshot.didSampleChip else { return }
        evaluate(
            id: "temperature",
            titleKey: "CPU temperature is high",
            value: snapshot.power.cpuTemperatureCelsius,
            threshold: temperatureThreshold,
            now: now
        )
    }

    private func evaluate(
        id: String,
        titleKey: String,
        value: Double?,
        threshold: Double,
        now: TimeInterval
    ) {
        guard let value, value >= threshold else {
            reset(id)
            return
        }

        guard let since = exceededSince[id] else {
            exceededSince[id] = now
            return
        }
        guard now - since >= Self.sustainInterval else { return }

        if let last = lastNotification[id], !repeatAlerts || now - last < 300 { return }
        lastNotification[id] = now

        // 只在生成文案时换算，触发条件和计时始终按摄氏度判断。
        let temperatureUnit = id == "temperature" ? TemperatureUnit.read(from: defaults) : nil
        let unit = temperatureUnit?.symbol ?? "%"
        let reading = temperatureUnit?.display(value) ?? value
        let limit = temperatureUnit?.display(threshold) ?? threshold
        let content = UNMutableNotificationContent()
        content.title = FanitoLocalization.string(titleKey)
        content.body = FanitoLocalization.format(
            "Now at %@%@; the configured threshold is %@%@.",
            // 向下取整，和设置里的「现在」一致
            String(Int(reading.rounded(.down))),
            unit,
            String(Int(limit.rounded())),
            unit
        )
        if alertSounds {
            content.sound = .default
        }
        send(UNNotificationRequest(identifier: "fanito.\(id).\(now)", content: content, trigger: nil))
    }

    private func reset(_ id: String) {
        lastNotification.removeValue(forKey: id)
        exceededSince.removeValue(forKey: id)
    }
}
