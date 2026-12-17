import AppKit

/// 设置里的「风扇」页。实时读数和输入中的控制点保留原视图。
final class FanSettings: SettingsPage {
    private var editingID: CoolingPresetID = .fallback
    private var editor: FanCurveSection?
    private var tiles: FanPresetSection?
    private var displayed: PageState?

    private struct PageState: Equatable {
        var service: FanController.ServiceState
        var error: String?
        var presetIDs: [CoolingPresetID]
        var presetTitles: [String]
        var running: FanController.Mode
        var editing: CoolingPresetID
        var sensor: FanCurveSensor
        var sources: [String]
        var alertCelsius: Double?
        var temperatureUnit: TemperatureUnit
        var duration: AutomaticRestoreDuration
        var launch: FanLaunchBehavior
    }

    override func didShow() {
        fanController.refreshServiceStatus()
        if let running = fanController.presets.first(where: \.isRunning) {
            editingID = running.id
        }
    }

    override func refresh() {
        let presets = fanController.presets
        if !presets.contains(where: { $0.id == editingID }) { editingID = .fallback }
        let sensor = fanController.curve(for: editingID).sensor
        let reading = fanController.temperatureReading
        let sources = FanCurveSensor.selectable(reading: reading, current: sensor).map { source in
            if let reading, !source.hasReading(in: reading) {
                return (source, FanitoLocalization.format("%@ (no reading)", source.title))
            }
            return (source, source.title)
        }
        let alerts = UserDefaults.standard.bool(forKey: PreferenceKey.notificationAlerts)
        let threshold = UserDefaults.standard.double(forKey: PreferenceKey.temperatureAlertThreshold)
        let alertCelsius = alerts && (sensor == .cpu || sensor == .maxChip) ? (threshold == 0 ? 80 : threshold) : nil
        let state = PageState(
            service: fanController.serviceState, error: fanController.lastError,
            presetIDs: presets.map(\.id), presetTitles: presets.map(\.title), running: fanController.activeMode,
            editing: editingID, sensor: sensor,
            sources: sources.map { $0.1 }, alertCelsius: editor?.isEditingValue == true ? displayed?.alertCelsius : alertCelsius,
            temperatureUnit: TemperatureUnit.current,
            duration: fanController.automaticRestoreDuration, launch: fanController.launchBehavior
        )
        if displayed != state {
            // 服务提示会改变画布位置，拖动时先保留坐标系，松开后再排版。
            if let editor, displayed?.editing == editingID, editor.isDragging {
                editor.afterDrag = { [weak self] in self?.refresh() }
                editor.refresh()
                return
            }
            let editor: FanCurveSection
            if let existing = self.editor, displayed?.editing == editingID,
               displayed?.alertCelsius == state.alertCelsius, displayed?.temperatureUnit == state.temperatureUnit {
                // 传感器临时缺失只改变来源菜单，不能让未输完的转速失焦并提前下发。
                if displayed?.sources != state.sources || displayed?.sensor != sensor { existing.updateSources(sources) }
                editor = existing
            } else {
                let selected = displayed?.editing == editingID ? self.editor?.selectedPointID : nil
                editor = FanCurveSection(
                    controller: fanController, presetID: editingID, selected: selected,
                    sources: sources, alertCelsius: state.alertCelsius, unit: state.temperatureUnit, menu: presetMenu(for: editingID)
                )
                self.editor = editor
            }
            displayed = state
            let tiles = FanPresetSection(presets: presets, editing: editingID, page: self)
            self.tiles = tiles
            var sections: [NSView] = []
            if state.service != .ready {
                sections.append(FanServiceNotice(controller: fanController))
            } else if let error = state.error {
                sections.append(FanitoFormSection(
                    title: FanitoLocalization.string("Control service"),
                    rows: [FanControlErrorRow(message: error, controller: fanController)]
                ))
            }
            sections += [tiles, editor.section, handBackSection()]
            setSections(sections)
        }
        tiles?.update(presets)
        editor?.refresh()
    }

    private func handBackSection() -> NSView {
        let duration = FanitoLocalization.string("Keep manual mode for")
        let launch = FanitoLocalization.string("When Fanito launches")
        let durationPicker = FanitoMenuPicker(
            title: duration, selection: fanController.automaticRestoreDuration,
            options: AutomaticRestoreDuration.allCases.map { ($0, $0.title) }
        ) { [weak self] in self?.fanController.automaticRestoreDuration = $0 }
        let launchPicker = FanitoMenuPicker(
            title: launch, selection: fanController.launchBehavior,
            options: FanLaunchBehavior.allCases.map { ($0, $0.title) }
        ) { [weak self] in self?.fanController.launchBehavior = $0 }
        return FanitoFormSection(
            title: FanitoLocalization.string("Hand back to macOS"),
            rows: [
                FanitoSideRow(duration,
                              detail: FanitoLocalization.string("When time is up, fans go back to macOS control"),
                              control: durationPicker),
                FanitoSideRow(launch, control: launchPicker)
            ],
            footer: FanitoLocalization.string(
                "When Fanito quits, the Mac sleeps or a write fails, fans go back to macOS immediately."
            )
        )
    }

    func editPreset(_ id: CoolingPresetID?) {
        window?.makeFirstResponder(nil)
        guard let next = id ?? fanController.createPreset() else { return }
        editingID = next
        refresh()
    }

    func presetMenu(for id: CoolingPresetID) -> NSMenu? {
        guard !id.isBuiltIn else { return nil }
        let menu = NSMenu()
        for (title, action) in [("Rename…", #selector(renamePreset)), ("Delete…", #selector(deletePreset))] {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let item = menu.addItem(withTitle: FanitoLocalization.string(title), action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id.token
        }
        return menu
    }

    private func preset(for sender: NSMenuItem) -> FanPreset? {
        guard let token = sender.representedObject as? String else { return nil }
        return fanController.presets.first { $0.id.token == token }
    }

    @objc private func renamePreset(_ sender: NSMenuItem) {
        guard let preset = preset(for: sender) else { return }
        rename(preset, name: preset.title)
    }

    private func rename(_ preset: FanPreset, name: String, problem: String? = nil) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = FanitoLocalization.string("Rename preset")
        alert.informativeText = problem ?? ""
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.font = .fanito(ofSize: NSFont.systemFontSize, weight: .regular)
        field.placeholderString = FanitoLocalization.string("Name")
        field.stringValue = name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: FanitoLocalization.string("Rename"))
        alert.addButton(withTitle: FanitoLocalization.string("Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  let problem = fanController.renamePreset(preset.id, to: field.stringValue) else { return }
            DispatchQueue.main.async {
                self.rename(preset, name: field.stringValue, problem: problem.message)
            }
        }
    }

    @objc private func deletePreset(_ sender: NSMenuItem) {
        guard let window, let preset = preset(for: sender) else { return }
        let alert = NSAlert()
        alert.messageText = FanitoLocalization.format("Delete “%@”?", preset.title)
        alert.informativeText = FanitoLocalization.string("The preset and its curve will be removed.")
        alert.addButton(withTitle: FanitoLocalization.string("Cancel")).keyEquivalent = "\u{1b}"
        let delete = alert.addButton(withTitle: FanitoLocalization.string("Delete"))
        delete.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.fanController.deletePreset(preset.id) }
        }
    }
}
