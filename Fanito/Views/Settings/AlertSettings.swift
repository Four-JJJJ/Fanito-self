import AppKit
import UserNotifications

final class AlertSettings: SettingsPage {
    private var notificationError: String?
    private var requestingPermission = false
    /// 系统设置里关掉了 Fanito 的通知权限
    private var systemDenied: Bool { authorization == .denied }
    private struct LayoutState: Equatable {
        let enabled: Bool
        let denied: Bool
        let error: String?
    }
    private var layoutState: LayoutState?
    private var notifications: FanitoFormSection?
    private var thresholds: SettingsGrid?
    private lazy var banner = FanitoSwitch(isOn: false) { [weak self] in self?.updateNotifications($0) }
    private let sound = FanitoSwitch(isOn: true) { UserDefaults.standard.set($0, forKey: PreferenceKey.alertSounds) }
    private let repeatAlerts = FanitoSwitch(isOn: false) { UserDefaults.standard.set($0, forKey: PreferenceKey.repeatAlerts) }
    private let cpu = ThresholdCell("CPU load", key: PreferenceKey.cpuAlertThreshold, initial: 85)
    private let memory = ThresholdCell("Memory used", key: PreferenceKey.memoryAlertThreshold, initial: 90)
    private let temperature = ThresholdCell("CPU temperature", key: PreferenceKey.temperatureAlertThreshold, initial: 80)
    private let disk = ThresholdCell("Disk space used", key: PreferenceKey.diskAlertThreshold, initial: 90, hint: "boot volume")

    private var activeObserver: NSObjectProtocol?
    private var authorization: UNAuthorizationStatus?

    override func didShow() {
        recheckPermission()
        // 用户去系统设置改完权限再切回来时重新检查
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckPermission() }
        }
    }

    override func didHide() {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
    }

    /// 重新查系统里的通知权限；权限变了就刷新页面，并清掉已经失效的错误提示。
    private func recheckPermission() {
        Task { @MainActor [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let status = settings.authorizationStatus
            guard let self, status != self.authorization else { return }
            self.authorization = status
            // 权限已经放行时，之前「没有授权」的错误提示就失效了
            if status != .denied, status != .notDetermined { self.notificationError = nil }
            self.refresh()
        }
    }

    static func permissionGuidance(for authorization: UNAuthorizationStatus?) -> FanitoSideRow? {
        guard authorization == .denied else { return nil }
        let title = FanitoLocalization.string("Open Notification Settings")
        let button = FanitoFlatButton(title) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
        return FanitoSideRow(FanitoLocalization.string("Notifications are turned off in System Settings"), control: button)
    }

    override func refresh() {
        let defaults = UserDefaults.standard
        let enabled = defaults.bool(forKey: PreferenceKey.notificationAlerts)
        banner.isEnabled = !requestingPermission
        banner.state = enabled ? .on : .off
        sound.isEnabled = enabled
        sound.state = (defaults.object(forKey: PreferenceKey.alertSounds) as? Bool ?? true) ? .on : .off
        repeatAlerts.isEnabled = enabled
        repeatAlerts.state = defaults.bool(forKey: PreferenceKey.repeatAlerts) ? .on : .off

        // 与提醒服务保持一致，磁盘使用率只看启动卷。
        let snapshot = monitor.snapshot
        cpu.update(now: snapshot.cpu.isAvailable ? snapshot.cpu.total : nil, enabled: enabled)
        memory.update(now: snapshot.memory.totalBytes > 0 ? snapshot.memory.usedPercent : nil, enabled: enabled)
        temperature.update(now: snapshot.power.cpuTemperatureCelsius, enabled: enabled, temperatureUnit: .current)
        disk.update(now: snapshot.volumes.first { $0.mountPath == "/" }?.usedPercent, enabled: enabled)

        let state = LayoutState(enabled: enabled, denied: systemDenied, error: notificationError)
        guard state != layoutState else { return }
        let deniedChanged = layoutState?.denied != systemDenied
        layoutState = state
        let error = notificationError.map { FanitoLocalization.string($0) }
        if !deniedChanged, let notifications, let thresholds {
            notifications.setFooter(error, color: FanitoSettingsTheme.error)
            updateLayout {
                thresholds.card.alphaValue = enabled ? 1 : 0.45
            }
            return
        }
        var rows: [NSView] = []
        if let guidance = Self.permissionGuidance(for: authorization) { rows.append(guidance) }
        let notifications = FanitoFormSection(
            title: FanitoLocalization.string("Notifications"),
            rows: rows + [
                FanitoSideRow(
                    FanitoLocalization.string("Notification banner"),
                    detail: FanitoLocalization.string(
                        "Notifies you when a reading stays at or above its threshold for 30 seconds"
                    ),
                    control: banner
                ),
                FanitoSideRow(FanitoLocalization.string("Play sound"), control: sound),
                FanitoSideRow(FanitoLocalization.string("Repeat every 5 min"), control: repeatAlerts)
            ],
            footer: error,
            footerColor: FanitoSettingsTheme.error
        )
        let thresholds = SettingsGrid(
            title: FanitoLocalization.string("Thresholds"), cells: [cpu, memory, temperature, disk],
            footer: FanitoLocalization.string("Memory alerts use the percentage of RAM in use, independent of memory pressure."),
            enabled: enabled
        )
        self.notifications = notifications
        self.thresholds = thresholds
        setSections([notifications, thresholds])
    }

    private func updateNotifications(_ isEnabled: Bool) {
        notificationError = nil
        if !isEnabled {
            UserDefaults.standard.set(false, forKey: PreferenceKey.notificationAlerts)
            return
        }
        requestingPermission = true
        refresh()
        Task { @MainActor [weak self] in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                UserDefaults.standard.set(granted, forKey: PreferenceKey.notificationAlerts)
                if !granted { self?.authorization = .denied }
            } catch {
                UserDefaults.standard.set(false, forKey: PreferenceKey.notificationAlerts)
                self?.notificationError = error.localizedDescription
            }
            self?.requestingPermission = false
            self?.refresh()
            self?.recheckPermission()
        }
    }
}

private final class ThresholdCell: NSView {
    private let key: String
    private var temperatureUnit: TemperatureUnit?
    private let hint: String?
    private let initial: Double
    private let reading = SettingsLabel("", size: 11, color: FanitoSettingsTheme.secondaryText)
    private let value = NumericLabel(font: .fanitoDigits(ofSize: 24, weight: .semibold), color: FanitoSettingsTheme.primaryText)
    private let stepper = FanitoStepper(size: NSSize(width: 28, height: 36))
    /// 当前显示单位下的阈值、上下限和每档步长
    private var displayed = 0.0
    private var limits = AlertMonitor.thresholdRange
    private var increment = 5.0
    var threshold: Double { temperatureUnit?.celsius(from: displayed) ?? displayed }

    init(_ title: String, key: String, initial: Double, hint: String? = nil) {
        self.key = key
        self.initial = initial
        self.hint = hint
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 62))
        let name = SettingsLabel(FanitoLocalization.string(title))
        name.setFrameOrigin(NSPoint(x: 14 - name.alignmentRectInsets.left, y: 32))
        addSubview(name)
        reading.font = .fanitoDigits(ofSize: 11, weight: .regular)
        reading.frame = NSRect(x: 14 - reading.alignmentRectInsets.left, y: 14, width: 173, height: 15)
        addSubview(reading)
        addSubview(value)

        stepper.onStep = { [weak self] in self?.step($0) }
        stepper.setAccessibilityLabel(name.stringValue)
        // 小圆底右缘对齐格子的内容边线，数字和它隔 10pt
        stepper.setFrameOrigin(NSPoint(x: 286 - 10 - stepper.frame.width / 2, y: bounds.midY - stepper.frame.height / 2))
        addSubview(stepper)
        value.frame = NSRect(x: stepper.frame.midX - 10 - 8 - 94, y: 14, width: 94, height: 32)
    }

    required init?(coder: NSCoder) { nil }

    private func step(_ direction: Int) {
        let next = min(max(displayed + Double(direction) * increment, limits.lowerBound), limits.upperBound)
        guard next != displayed else { return }
        displayed = next
        UserDefaults.standard.set(threshold, forKey: key)
    }

    func update(now: Double?, enabled: Bool, temperatureUnit: TemperatureUnit? = nil) {
        if let temperatureUnit, self.temperatureUnit != temperatureUnit {
            self.temperatureUnit = temperatureUnit
            limits = temperatureUnit.display(AlertMonitor.thresholdRange.lowerBound)...temperatureUnit.display(
                AlertMonitor.thresholdRange.upperBound
            )
            // 保持每档 5°C 的实际温差。
            increment = temperatureUnit.display(5) - temperatureUnit.display(0)
        }
        let next = AlertMonitor.threshold(in: .standard, key: key, fallback: initial)
        displayed = min(max(temperatureUnit?.display(next) ?? next, limits.lowerBound), limits.upperBound)
        stepper.isEnabled = enabled
        let unit = temperatureUnit?.symbol ?? "%"
        let text = (AlertMonitor.digits(next, temperatureUnit: temperatureUnit) ?? "—") + unit
        if value.stringValue != text {
            value.setNumericText(text, fit: false)
            stepper.setAccessibilityValue(text)
        }

        let digits = now.flatMap { AlertMonitor.digits($0, temperatureUnit: temperatureUnit) }
        let nowText = FanitoLocalization.format("Now %@", digits.map { $0 + unit } ?? "—")
        let detail = hint.map { FanitoLocalization.string($0) + " · " + nowText } ?? nowText
        if reading.stringValue != detail { reading.stringValue = detail }
    }
}
