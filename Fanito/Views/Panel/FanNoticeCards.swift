import AppKit
import QuartzCore

extension FanController {
    var controlWarning: String? {
        if let lastError { return lastError }
        switch phase {
        case .recoveryRequired:
            return FanitoLocalization.string(fans.contains { $0.isManual == true }
                ? "The fans are still in manual mode." : "The hand-back to macOS has not been confirmed.")
        case .unknown: return FanitoLocalization.string("Fan control status is unknown.")
        default: return nil
        }
    }
}

/// 控制服务未安装、待批准或不可用时常驻，不能关闭。
final class FanServiceCard: NSView {
    override var isFlipped: Bool { true }
    let state: FanController.ServiceState

    init(controller: FanController) {
        state = controller.serviceState
        super.init(frame: NSRect(x: 0, y: 0, width: 368, height: 50))
        let title: String
        let subtitle: String
        let action: String?
        let badge: String
        let isError: Bool
        switch state {
        case .requiresApproval:
            (title, subtitle, action, badge, isError) = ("Allow Fanito in System Settings",
                FanitoLocalization.string("General › Login Items & Extensions"), "Open", "gearshape.fill", false)
        case .unavailable(let reason):
            (title, subtitle, action, badge, isError) = ("Control service unavailable", reason, "Reinstall", "xmark", true)
        case .needsApplicationsFolder:
            (title, subtitle, action, badge, isError) = ("Move Fanito to Applications first",
                FanitoLocalization.string("Drag it into the Applications folder, then open it again."), nil, "folder.fill", false)
        default:
            (title, subtitle, action, badge, isError) = ("Install the fan control service",
                FanitoLocalization.string("Fanito needs it to set fan speeds"), "Install", "lock.fill", false)
        }
        let mark = NSImageView(frame: NSRect(x: 12, y: 13, width: 24, height: 24))
        mark.wantsLayer = true
        mark.image = MenuBarIcon.fanImage(side: 24)
        mark.contentTintColor = FanitoPalette.foreground
        addSubview(mark)
        let symbol = NSImageView(frame: NSRect(x: 25, y: 26, width: 12, height: 12))
        let cutout = CAShapeLayer()
        let path = CGMutablePath()
        path.addRect(mark.bounds)
        path.addEllipse(in: mark.convert(symbol.frame.insetBy(dx: -2, dy: -2), from: self))
        cutout.path = path
        cutout.fillRule = .evenOdd
        cutout.frame = mark.bounds
        mark.layer?.mask = cutout
        symbol.image = NSImage(systemSymbolName: badge, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 6.5, weight: .bold))
        symbol.contentTintColor = isError ? .white : FanitoPalette.foreground
        addSubview(symbol)

        var right: CGFloat = bounds.width - 10
        if isError {
            let retry = noticeIcon("arrow.clockwise", title: "Try again", radius: 6) { [weak controller, state] in
                guard let controller, controller.serviceState == state else { return }
                controller.refreshServiceStatus()
            }
            retry.frame = NSRect(x: bounds.width - 30, y: 14, width: 22, height: 22)
            addSubview(retry)
            right = retry.frame.minX - 10
        }
        var button: PanelButton?
        if let action {
            let actionButton = PanelButton(title: FanitoLocalization.string(action), prominent: true) { [weak controller, state] in
                // 退场期间旧按钮仍可能收到松手事件，不能按新状态执行另一种操作。
                guard let controller, controller.serviceState == state else { return }
                switch state {
                case .requiresApproval: controller.openLoginItemsSettings()
                case .notInstalled, .unavailable: controller.installService()
                default: break
                }
            }
            actionButton.pressScale = 0.96
            let width = ceil((actionButton.title as NSString).size(withAttributes: [.font: actionButton.font!]).width) + 20
            actionButton.frame = NSRect(x: right - width, y: 13, width: width, height: 24)
            addSubview(actionButton)
            button = actionButton
        }

        let heading = fanText(12.5, .semibold, color: FanitoPalette.foreground)
        heading.stringValue = FanitoLocalization.string(title)
        heading.frame = NSRect(x: 44, y: 10, width: (button?.frame.minX ?? right) - 52, height: 16)
        // 重装和重试并排时，较宽的等宽字体会挤掉标题末尾。
        let naturalWidth = heading.fittingSize.width
        if naturalWidth > heading.frame.width {
            let scale = (heading.frame.width - 4) / (naturalWidth - 4)
            heading.font = .fanito(ofSize: max(10, 12.5 * scale), weight: .semibold)
        }
        addSubview(heading)
        let detail = fanText(11, color: FanitoPalette.foregroundTertiary)
        detail.lineBreakMode = .byTruncatingMiddle
        detail.stringValue = subtitle
        if isError {
            detail.toolTip = subtitle
            detail.enableNoticeCopy()
        }
        detail.frame = NSRect(x: 44, y: 27, width: heading.frame.width, height: 14)
        addSubview(detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.foreground.opacity(0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        if case .unavailable = state { FanitoPalette.red.setFill() }
        else { FanitoPalette.chipSelected.setFill() }
        NSBezierPath(ovalIn: NSRect(x: 25, y: 26, width: 12, height: 12)).fill()
    }
}

/// 硬件或写入错误保留完整说明，只关闭当前这条提示。
final class FanErrorCard: NSView {
    override var isFlipped: Bool { true }
    let message: String
    let persistent: Bool

    init(message: String, persistent: Bool = false, onDismiss: @escaping () -> Void) {
        self.message = message
        self.persistent = persistent
        super.init(frame: NSRect(x: 0, y: 0, width: 368, height: 40))
        let symbol = NSImageView(frame: NSRect(x: 12, y: 10, width: 20, height: 20))
        symbol.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        symbol.contentTintColor = FanitoPalette.red
        addSubview(symbol)
        let label = NSTextField(wrappingLabelWithString: message)
        label.textColor = FanitoPalette.foreground
        label.font = .fanito(ofSize: 12)
        label.enableNoticeCopy()
        let width = bounds.width - (persistent ? 52 : 80)
        let measured = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
        let height = max(20, ceil(measured?.height ?? label.fittingSize.height))
        label.frame = NSRect(x: 40, y: 10, width: width, height: height)
        addSubview(label)
        setFrameSize(NSSize(width: bounds.width, height: height + 20))
        guard !persistent else { return }
        let dismiss = noticeIcon("xmark", title: "Dismiss", radius: 10, action: onDismiss)
        dismiss.frame = NSRect(x: bounds.width - 32, y: 10, width: 20, height: 20)
        addSubview(dismiss)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.red.opacity(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 14, yRadius: 14).fill()
    }
}

private func noticeIcon(_ symbol: String, title: String, radius: CGFloat, action: @escaping () -> Void) -> PanelButton {
    let button = PanelButton(symbol: symbol, size: 10, weight: .bold, radius: radius, action: action)
    button.plain = true
    button.pressScale = 0.92
    button.contentTintColor = FanitoPalette.foregroundSecondary
    button.toolTip = FanitoLocalization.string(title)
    button.setAccessibilityLabel(button.toolTip)
    return button
}

private extension NSTextField {
    func enableNoticeCopy() {
        let menu = NSMenu()
        menu.addItem(withTitle: FanitoLocalization.string("Copy"), action: #selector(copyFanNotice), keyEquivalent: "").target = self
        self.menu = menu
    }

    @objc func copyFanNotice() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(stringValue, forType: .string)
    }
}
