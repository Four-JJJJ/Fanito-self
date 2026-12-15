import AppKit
import Combine

final class PanelHeader: NSView {
    override var isFlipped: Bool { true }
    private lazy var version = PanelButton(symbol: "chevron.right", size: 9, radius: 11) { [weak self] in
        (self?.window as? FanitoPanel)?.dismiss()
        self?.updates.checkForUpdates()
    }
    private let updates: UpdateController

    init(updates: UpdateController) {
        self.updates = updates
        super.init(frame: NSRect(x: 16, y: 0, width: 368, height: 60.5))
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.frame = NSRect(x: 0, y: 14, width: 22, height: 22)
        let name = NSTextField(labelWithString: "Fanito")
        name.font = .fanito(ofSize: 13, weight: .semibold)
        name.textColor = FanitoPalette.foreground
        name.sizeToFit()
        name.setFrameOrigin(NSPoint(x: 24, y: 25 - name.frame.height / 2))
        version.plain = true
        version.font = .fanito(ofSize: 12)
        version.imagePosition = .imageTrailing
        addSubview(icon)
        addSubview(name)
        addSubview(version)
    }

    required init?(coder: NSCoder) { nil }

    func refresh() {
        let available = updates.availableVersion
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        version.title = available.map { FanitoLocalization.format("New version %@", $0) } ?? "v\(current)"
        version.contentTintColor = available == nil ? FanitoPalette.foregroundSecondary : .controlAccentColor
        version.isEnabled = updates.canCheckForUpdates
        version.toolTip = FanitoLocalization.string(available == nil ? "Check for Updates…" : "Install the new version")
        version.setAccessibilityLabel(version.title)
        let width = min(260, ceil((version.title as NSString).size(withAttributes: [.font: version.font!]).width) + 22)
        version.frame = NSRect(x: bounds.width + 4 - width, y: 14, width: width, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        FanitoPalette.line.setFill()
        NSRect(x: 0, y: 48, width: bounds.width, height: 0.5).fill()
    }
}

final class PanelFooter: NSView {
    override var isFlipped: Bool { true }
    private let uptime = NSTextField(labelWithString: "")
    private let settings: PanelButton
    private let quit = PanelButton(symbol: "power", radius: 14) { NSApp.terminate(nil) }
    private var timer: AnyCancellable?

    init(openSettings: @escaping () -> Void) {
        settings = PanelButton(symbol: "gearshape", radius: 14, action: openSettings)
        super.init(frame: NSRect(x: 16, y: 0, width: 368, height: 50))
        uptime.frame = NSRect(x: -2, y: 16, width: 302, height: 17)
        addSubview(uptime)
        for (button, x) in [(settings, 306), (quit, 340)] {
            button.pressScale = 0.94
            button.frame = NSRect(x: x, y: 10, width: 28, height: 28)
            button.contentTintColor = FanitoPalette.foregroundSecondary
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { nil }

    func refresh(active: Bool) {
        guard active else { timer = nil; return }
        for (button, key, shortcut) in [(settings, "Settings", "⌘,"), (quit, "Quit", "⌘Q")] {
            let title = FanitoLocalization.string(key)
            button.setAccessibilityLabel(title)
            button.toolTip = "\(title) \(shortcut)"
        }
        uptime.toolTip = FanitoLocalization.string("Time since this Mac last started.")
        updateUptime()
        if timer == nil {
            timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in self?.updateUptime() }
        }
    }

    private func updateUptime() {
        let total = Int(ProcessInfo.processInfo.systemUptime)
        let days = total / 86_400, hours = total % 86_400 / 3_600
        var parts: [(Int, String)] = []
        if days > 0 { parts.append((days, "d")) }
        if days > 0 || hours > 0 { parts.append((hours, "h")) }
        parts += [(total % 3_600 / 60, "min"), (total % 60, "s")]

        let label: [NSAttributedString.Key: Any] = [.font: NSFont.fanito(ofSize: 11),
                                                  .foregroundColor: FanitoPalette.foregroundSecondary]
        let number: [NSAttributedString.Key: Any] = [.font: NSFont.fanitoDigits(ofSize: 12, weight: .bold),
                                                   .foregroundColor: FanitoPalette.foreground]
        let text = NSMutableAttributedString(string: FanitoLocalization.string("Up"), attributes: label)
        for (value, unit) in parts {
            text.append(NSAttributedString(string: " \(value)", attributes: number))
            text.append(NSAttributedString(string: " " + FanitoLocalization.string(unit), attributes: label))
        }
        uptime.attributedStringValue = text
    }
}
