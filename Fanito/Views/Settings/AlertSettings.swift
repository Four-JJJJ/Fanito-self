import AppKit
import UserNotifications

final class AlertSettings: SettingsPage {
    private var notificationError: String?
    private var requestingPermission = false
    /// 系统设置里关掉了 Fanito 的通知权限
    private var systemDenied = false
    private struct LayoutState: Equatable {
        let enabled: Bool
        let denied: Bool
        let footnote: String?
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
            let denied = status == .denied
            guard let self, status != self.authorization || denied != self.systemDenied else { return }
            self.authorization = status
            self.systemDenied = denied
            // 权限已经放行时，之前「没有授权」的错误提示就失效了
            if status != .denied, status != .notDetermined { self.notificationError = nil }
            self.refresh()
        }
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
        cpu.update(now: snapshot.cpu.total, enabled: enabled)
        memory.update(now: snapshot.memory.usedPercent, enabled: enabled)
        temperature.update(now: snapshot.power.cpuTemperatureCelsius, enabled: enabled, temperatureUnit: .current)
        disk.update(now: snapshot.volumes.first { $0.mountPath == "/" }?.usedPercent, enabled: enabled)

        let footnote: String?
        if !enabled {
            footnote = FanitoLocalization.string("Turn on the notification banner above for these thresholds to take effect.")
        } else if temperature.threshold < FanCurveProfile.maximumCelsius {
            footnote = FanitoLocalization.string(
                "Fan curves whose temperature source includes the CPU also mark the CPU temperature threshold."
            )
        } else {
            footnote = nil
        }
        let state = LayoutState(enabled: enabled, denied: systemDenied, footnote: footnote, error: notificationError)
        guard state != layoutState else { return }
        let deniedChanged = layoutState?.denied != systemDenied
        layoutState = state
        let error = notificationError.map { FanitoLocalization.string($0) }
        if !deniedChanged, let notifications, let thresholds {
            notifications.setFooter(error, color: FanitoSettingsTheme.error)
            thresholds.setFooter(footnote)
            updateLayout {
                thresholds.card.alphaValue = enabled ? 1 : 0.45
            }
            return
        }
        var rows: [NSView] = []
        if systemDenied {
            rows.append(FanitoSideRow(
                FanitoLocalization.string("Notifications are turned off in System Settings"),
                detail: FanitoLocalization.string("Fanito alerts can't appear until you allow them there."),
                control: FanitoFlatButton(FanitoLocalization.string("Open Notification Settings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            ))
        }
        let notifications = FanitoFormSection(
            title: FanitoLocalization.string("Notifications"),
            rows: rows + [
                FanitoSideRow(
                    FanitoLocalization.string("Notification banner"),
                    detail: FanitoLocalization.string(
                        "Uses a system notification when a reading stays at or above its threshold below for 30 seconds"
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
            footer: footnote, enabled: enabled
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
                self?.notificationError = granted ? nil : "Notification permission was not granted."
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
    private let stepper = ThresholdStepper()
    var threshold: Double { temperatureUnit?.celsius(from: stepper.doubleValue) ?? stepper.doubleValue }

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

        stepper.minValue = AlertMonitor.thresholdRange.lowerBound
        stepper.maxValue = AlertMonitor.thresholdRange.upperBound
        stepper.increment = 5
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(changeThreshold)
        stepper.setAccessibilityLabel(name.stringValue)
        stepper.sizeToFit()
        stepper.setFrameOrigin(NSPoint(x: 286 - stepper.frame.width, y: bounds.midY - stepper.frame.height / 2))
        stepper.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited], owner: stepper
        ))
        addSubview(stepper)
        value.frame = NSRect(x: stepper.frame.minX - 104, y: 14, width: 94, height: 32)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func changeThreshold() {
        UserDefaults.standard.set(threshold, forKey: key)
    }

    func update(now: Double?, enabled: Bool, temperatureUnit: TemperatureUnit? = nil) {
        if let temperatureUnit, self.temperatureUnit != temperatureUnit {
            self.temperatureUnit = temperatureUnit
            stepper.minValue = temperatureUnit.display(AlertMonitor.thresholdRange.lowerBound)
            stepper.maxValue = temperatureUnit.display(AlertMonitor.thresholdRange.upperBound)
            // 保持每档 5°C 的实际温差。
            stepper.increment = temperatureUnit.display(5) - temperatureUnit.display(0)
        }
        let stored = UserDefaults.standard.double(forKey: key)
        let next = stored == 0 ? initial : stored
        let displayed = temperatureUnit?.display(next) ?? next
        if stepper.doubleValue != displayed { stepper.doubleValue = displayed }
        stepper.isEnabled = enabled
        let unit = temperatureUnit?.symbol ?? "%"
        let text = "\(Int(stepper.doubleValue.rounded()))\(unit)"
        if value.stringValue != text {
            value.setNumericText(text, fit: false)
            stepper.setAccessibilityValueDescription(text)
        }

        // 89.8% 还没到 90% 的阈值，不能四舍五入。
        let nowText = FanitoLocalization.format("Now %@", now.map {
            "\(Int((temperatureUnit?.display($0) ?? $0).rounded(.down)))\(unit)"
        } ?? "—")
        let detail = hint.map { FanitoLocalization.string($0) + " · " + nowText } ?? nowText
        if reading.stringValue != detail { reading.stringValue = detail }
    }
}

private final class ThresholdStepper: NSStepper {
    private var hovered = false
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if hovered && isEnabled {
            FanitoSettingsTheme.primaryText.opacity(0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }
}
