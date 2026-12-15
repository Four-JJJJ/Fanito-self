import AppKit

final class AboutSettings: SettingsPage {
    private var exportError: String?
    private var language: AppLanguage { FanitoLocalization.currentLanguage }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    override func refresh() {
        let content = NSView()
        let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
        icon.image = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 96 * 185 / 824
        icon.layer?.cornerCurve = .continuous
        icon.layer?.masksToBounds = true
        icon.setAccessibilityElement(false)

        let secondary = FanitoSettingsTheme.secondaryText
        let versionLabel = SettingsLabel(
            FanitoLocalization.format("Version %@ · Build %@", version, build),
            size: 12, color: secondary
        )
        versionLabel.font = .fanitoDigits(ofSize: 12, weight: .regular)
        versionLabel.sizeToFit()

        let check = FanitoFlatButton(
            FanitoLocalization.string("Check for updates"), symbol: "arrow.triangle.2.circlepath"
        ) { [weak self] in self?.updates.checkForUpdates() }
        check.isEnabled = updates.canCheckForUpdates
        let export = FanitoFlatButton(
            FanitoLocalization.string("Export diagnostics…"), symbol: "square.and.arrow.up"
        ) { [weak self] in self?.exportDiagnostics() }
        let quit = FanitoFlatButton(FanitoLocalization.string("Quit"), destructive: true, symbol: "power") {
            NSApp.terminate(nil)
        }
        let buttons = NSView()
        for button in [check, export, quit] {
            button.setFrameOrigin(NSPoint(x: buttons.frame.width + (buttons.subviews.isEmpty ? 0 : 8), y: 0))
            buttons.addSubview(button)
            buttons.setFrameSize(NSSize(width: button.frame.maxX, height: button.frame.height))
        }

        var rows: [(NSView, CGFloat)] = [
            (icon, 16),
            (SettingsLabel("Fanito", size: 20, weight: .semibold), 16),
            (SettingsLabel(FanitoLocalization.string("Every spin, just right."), color: secondary), 4),
            (versionLabel, 12),
            (SettingsLabel(FanitoSystemInfo.description(language: language), size: 12, color: secondary), 2),
            (buttons, 24)
        ]
        if let message = exportError ?? updates.configurationError.map({ FanitoLocalization.string($0) }) {
            let label = SettingsLabel(
                message, size: 12, color: exportError == nil ? secondary : FanitoSettingsTheme.error, width: 600
            )
            label.alignment = .center
            rows.append((label, 12))
        }
        let height = rows.reduce(CGFloat(16)) { $0 + $1.0.frame.height + $1.1 }
        content.setFrameSize(NSSize(width: 600, height: height))
        var y = height
        for (row, spacing) in rows {
            y -= row.frame.height + spacing
            row.setFrameOrigin(NSPoint(x: (600 - row.frame.width) / 2, y: y))
            content.addSubview(row)
        }
        setSections([content])
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FanitoLocalization.string("Fanito Diagnostics.txt")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let snapshot = monitor.snapshot
        let report = """
        Fanito \(version) (\(build))
        \(FanitoSystemInfo.description(language: language))
        \(FanitoLocalization.string("Host")): \(SystemSampler.computerName())
        CPU: \(Int(snapshot.cpu.total.rounded()))%
        \(FanitoLocalization.string("Memory")): \(Int(snapshot.memory.usedPercent.rounded()))%
        \(FanitoLocalization.string("Volumes")): \(SystemSampler.mountedVolumeCount())
        \(FanitoLocalization.string("Generated")): \(Date.now.formatted(.dateTime.year().month().day().hour().minute().second().locale(language.locale)))
        """
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            exportError = nil
        } catch {
            exportError = error.localizedDescription
        }
        refresh()
    }
}
