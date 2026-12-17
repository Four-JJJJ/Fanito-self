import AppKit

/// 服务未就绪时固定提示，只有下发错误可以关闭。
final class FanServiceNotice: NSView {
    override var isFlipped: Bool { true }
    private let isError: Bool
    private let progress = NSProgressIndicator()
    private var buttons: [FanitoFlatButton] = []

    init(controller: FanController) {
        let title: String
        let detail: String
        let symbol: String
        let state = controller.serviceState
        switch state {
        case .checking:
            title = FanitoLocalization.string("Checking the control service…")
            detail = FanitoLocalization.string("This only takes a moment.")
            symbol = "shield"
        case .notInstalled:
            title = FanitoLocalization.string("Control service not installed")
            detail = FanitoLocalization.string("Install it so Fanito can set fan speeds.")
            symbol = "shield"
        case .requiresApproval:
            title = FanitoLocalization.string("Allow the control service in System Settings")
            detail = FanitoLocalization.string("Turn on Fanito under Login Items in System Settings, then come back.")
            symbol = "exclamationmark.shield"
        case .unavailable(let reason):
            title = FanitoLocalization.string("Control service unavailable")
            detail = reason
            symbol = "xmark.shield"
        case .needsApplicationsFolder:
            title = FanitoLocalization.string("Move Fanito to Applications first")
            detail = FanitoLocalization.string("Drag it into the Applications folder, then open it again.")
            symbol = "exclamationmark.shield"
        case .ready:
            title = ""
            detail = ""
            symbol = "shield"
        }
        if case .unavailable = state { isError = true } else { isError = false }
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 0))

        switch state {
        case .notInstalled, .unavailable:
            if isError {
                buttons.append(FanitoFlatButton(FanitoLocalization.string("Check Again")) {
                    controller.refreshServiceStatus()
                })
            }
            buttons.append(FanitoFlatButton(FanitoLocalization.string(isError ? "Reinstall" : "Install"), prominent: true) {
                [weak self] in
                self?.startBusy()
                controller.installService()
            })
        case .requiresApproval:
            buttons.append(FanitoFlatButton(FanitoLocalization.string("Open System Settings"), prominent: true) {
                controller.openLoginItemsSettings()
            })
        case .checking, .ready, .needsApplicationsFolder: break
        }

        let textWidth = 528 - buttons.reduce(0) { $0 + $1.frame.width + 8 } - 8
        let heading = SettingsLabel(title, size: 13, weight: .semibold, width: textWidth)
        let subheading = SettingsLabel(detail, size: 11, color: isError ? FanitoSettingsTheme.error : FanitoSettingsTheme.secondaryText,
                                      width: textWidth)
        if isError { subheading.enableCopy() }
        let height = max(32, heading.frame.height + subheading.frame.height + 2)
        let center = 12 + height / 2
        heading.setFrameOrigin(NSPoint(x: 58, y: 12))
        subheading.setFrameOrigin(NSPoint(x: 58, y: heading.frame.maxY + 2))
        addSubview(heading)
        addSubview(subheading)

        var x: CGFloat = 586
        for button in buttons.reversed() {
            x -= button.frame.width
            button.setFrameOrigin(NSPoint(x: x, y: center - 14))
            addSubview(button)
            x -= 8
        }

        progress.style = .spinning
        progress.controlSize = .small
        progress.frame = NSRect(x: state == .checking ? 22 : 570, y: center - 8, width: 16, height: 16)
        progress.isDisplayedWhenStopped = false
        addSubview(progress)
        if state == .checking {
            progress.startAnimation(nil)
        } else {
            let icon = NSImageView(frame: NSRect(x: 20, y: center - 10, width: 20, height: 20))
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            icon.contentTintColor = isError ? FanitoSettingsTheme.error : FanitoSettingsTheme.primaryText
            addSubview(icon)
        }
        frame.size.height = height + 24
        if let error = controller.controlWarning {
            let row = FanControlErrorRow(message: error, controller: controller)
            row.setFrameOrigin(NSPoint(x: 14, y: bounds.height))
            addSubview(row)
            frame.size.height += row.frame.height + 12
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let ink = isError ? FanitoSettingsTheme.error : FanitoSettingsTheme.primaryText
        ink.opacity(isError ? 0.1 : 0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        ink.opacity(isError ? 0.12 : 0.08).setFill()
        NSBezierPath(ovalIn: NSRect(x: 14, y: progress.frame.midY - 16, width: 32, height: 32)).fill()
    }

    private func startBusy() {
        buttons.forEach { $0.isHidden = true }
        progress.startAnimation(nil)
        // 状态或错误变化会换掉整行；没有变化时在两秒后恢复操作。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.buttons.forEach { $0.isHidden = false }
            self?.progress.stopAnimation(nil)
        }
    }
}

final class FanControlErrorRow: NSView {
    override var isFlipped: Bool { true }

    init(message: String, controller: FanController) {
        let label = SettingsLabel(message, size: 12, color: FanitoSettingsTheme.error, width: 534)
        label.enableCopy()
        super.init(frame: NSRect(x: 0, y: 0, width: 572, height: max(22, label.frame.height)))
        addSubview(label)
        guard controller.phase != .recoveryRequired, controller.phase != .unknown else { return }
        let dismiss = FanitoFlatButton("", compact: true, symbol: "xmark") { controller.dismissError() }
        dismiss.toolTip = FanitoLocalization.string("Dismiss")
        dismiss.setAccessibilityLabel(dismiss.toolTip)
        dismiss.frame.origin.x = 550
        addSubview(dismiss)
    }

    required init?(coder: NSCoder) { nil }
}

private extension SettingsLabel {
    func enableCopy() {
        let context = NSMenu()
        let copy = context.addItem(withTitle: FanitoLocalization.string("Copy"), action: #selector(copyError), keyEquivalent: "")
        copy.target = self
        menu = context
    }

    @objc func copyError() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(stringValue, forType: .string)
    }
}
