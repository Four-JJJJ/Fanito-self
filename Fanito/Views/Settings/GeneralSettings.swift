import AppKit
import ServiceManagement

final class GeneralSettings: SettingsPage {
    private var loginItemError: String?
    private lazy var fonts = FanitoFont.options()
    private var fontFamily: String?
    private var appearancePicker: FanitoMenuPicker?
    private var intervalPicker: FanitoMenuPicker?
    private var startup: FanitoFormSection?
    private lazy var login = FanitoSwitch(isOn: false) { [weak self] in self?.updateLoginItem($0) }
    private let dock = FanitoSwitch(isOn: false) { UserDefaults.standard.set($0, forKey: PreferenceKey.showDockIcon) }

    override func refresh() {
        let defaults = UserDefaults.standard
        let appearance = AppAppearance(rawValue: defaults.string(forKey: PreferenceKey.appearance) ?? "") ?? .system
        let samplingInterval = defaults.object(forKey: PreferenceKey.samplingInterval) as? Double ?? 0.5
        let intervals = [0.3, 0.5, 1.0, 2.0, 5.0]
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        dock.state = defaults.bool(forKey: PreferenceKey.showDockIcon) ? .on : .off
        // 换字体才需重新测量整页。其它偏好变化保留原菜单和焦点。
        if fontFamily == FanitoFont.family {
            appearancePicker?.updateSelection(AppAppearance.allCases.firstIndex(of: appearance))
            intervalPicker?.updateSelection(intervals.firstIndex(of: samplingInterval))
            return
        }
        fontFamily = FanitoFont.family
        let appearanceTitle = FanitoLocalization.string("Appearance")
        let fontTitle = FanitoLocalization.string("Font")
        let languageTitle = FanitoLocalization.string("Language")
        let picker = FanitoMenuPicker(
            title: appearanceTitle, selection: appearance,
            options: AppAppearance.allCases.map {
                ($0, $0 == .system ? FanitoLocalization.string("Follow system") : $0.title)
            }
        ) { defaults.set($0.rawValue, forKey: PreferenceKey.appearance) }
        appearancePicker = picker
        let appearanceSection = FanitoFormSection(title: appearanceTitle, rows: [
            FanitoSideRow(appearanceTitle, control: picker),
            FanitoSideRow(fontTitle, control: FanitoMenuPicker(
                title: fontTitle, selection: FanitoFont.family, options: fonts
            ) { FanitoFont.select($0) }),
            FanitoSideRow(languageTitle, control: FanitoMenuPicker(
                title: languageTitle, selection: FanitoLocalization.currentLanguage,
                options: [(.english, "English"), (.simplifiedChinese, "简体中文")],
                action: FanitoLocalization.setLanguage
            ))
        ])

        let startup = FanitoFormSection(title: FanitoLocalization.string("Startup"), rows: [
            FanitoSideRow(FanitoLocalization.string("Launch at login"), control: login),
            FanitoSideRow(FanitoLocalization.string("Show Dock icon"), control: dock)
        ], footer: loginItemError, footerColor: FanitoSettingsTheme.error)
        self.startup = startup

        let intervalTitle = FanitoLocalization.string("Sampling interval")
        let interval = FanitoMenuPicker(
            title: intervalTitle,
            selection: samplingInterval,
            options: intervals.map { interval in
                let value = interval.rounded() == interval ? String(Int(interval)) : String(format: "%.1f", interval)
                return (interval, FanitoLocalization.format("%@ s", value))
            }
        ) { defaults.set($0, forKey: PreferenceKey.samplingInterval) }
        intervalPicker = interval
        let sampling = FanitoFormSection(
            title: FanitoLocalization.string("Data refresh"),
            rows: [FanitoSideRow(intervalTitle, control: interval)],
            footer: FanitoLocalization.string("Shorter intervals give smoother graphs and use slightly more CPU.")
        )
        setSections([appearanceSection, startup, sampling])
    }

    private func updateLoginItem(_ isEnabled: Bool) {
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
        }
        updateLayout { startup?.setFooter(loginItemError, color: FanitoSettingsTheme.error) }
        refresh()
    }
}
