import AppKit

final class AboutSettings: SettingsPage {
    // 导出状态放在页面之外：切走设置页会销毁实例，导出完成时不能再碰旧页面（刷新会通过高度回调改动设置窗口）
    private static var exportError: String?
    private static var isExporting = false
    private static weak var visiblePage: AboutSettings?
    private var exportError: String? { Self.exportError }
    private var isExporting: Bool { Self.isExporting }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    override func didShow() { Self.visiblePage = self }

    override func didHide() {
        if Self.visiblePage === self { Self.visiblePage = nil }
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
            FanitoLocalization.format("Version %@ (%@) · macOS %@", version, build, FanitoSystemInfo.versionNumber),
            size: 12, color: secondary
        )
        versionLabel.font = .fanitoDigits(ofSize: 12, weight: .regular)
        versionLabel.sizeToFit()

        let check = FanitoFlatButton(
            FanitoLocalization.string("Check for updates"), symbol: "arrow.triangle.2.circlepath"
        ) { [weak self] in self?.updates.checkForUpdates() }
        check.isEnabled = updates.canCheckForUpdates
        let export = FanitoFlatButton(
            FanitoLocalization.string("Export logs"), symbol: "square.and.arrow.up"
        ) { [weak self] in self?.exportDiagnostics() }
        export.isEnabled = !isExporting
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
        guard !isExporting else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FanitoLocalization.string("Fanito Logs.txt")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // 读传感器和 log show 在后台跑，导出期间按钮禁用
        Self.isExporting = true
        refresh()
        let (monitor, fanController) = (monitor, fanController)
        Task {
            let report = await DiagnosticsReport.generate(monitor: monitor, fanController: fanController)
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                Self.exportError = nil
            } catch {
                Self.exportError = error.localizedDescription
            }
            Self.isExporting = false
            Self.visiblePage?.refresh()
        }
    }
}
