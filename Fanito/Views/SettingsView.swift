import AppKit
import SwiftUI

enum SettingsSection: String, CaseIterable {
    case fans, display, alerts, general, about

    var id: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }

    var title: String {
        let key: String = switch self {
        case .fans: "Fans"
        case .display: "Display"
        case .alerts: "Alerts"
        case .general: "General"
        case .about: "About"
        }
        return FanitoLocalization.string(key)
    }

    var icon: NSImage? {
        switch self {
        case .fans: NSImage(named: "FanBlades")
        case .display: NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        case .alerts: NSImage(systemSymbolName: "bell", accessibilityDescription: nil)
        case .general: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        case .about: NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        }
    }

    var needsLiveData: Bool { self != .general && self != .about }
}

class SettingsPage: NSView {
    let monitor: SystemMonitor
    let fanController: FanController
    let updates: UpdateController
    var heightDidChange: ((CGFloat, Bool) -> Void)?
    override var isFlipped: Bool { true }

    init(monitor: SystemMonitor, fanController: FanController, updates: UpdateController) {
        self.monitor = monitor
        self.fanController = fanController
        self.updates = updates
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 0))
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func didShow() {}
    func didHide() {}
    func refresh() {}

    func setSections(_ sections: [NSView]) {
        subviews = sections
        updateLayout(animated: false) {}
    }

    func updateLayout(animated: Bool = true, animation: Animation = FanitoMotion.standard,
                      animateWindow: Bool = true, changes: () -> Void, completion: (() -> Void)? = nil) {
        var targetHeight: CGFloat = 0
        func update() {
            changes()
            var y: CGFloat = 16
            for (index, view) in subviews.enumerated() {
                if index > 0 { y += 20 }
                view.frame.origin = NSPoint(x: 20, y: y)
                y += (view as? SettingsSectionView)?.targetHeight ?? view.frame.height
            }
            targetHeight = y + 16
        }
        if animated, window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.animate(animation, changes: update, completion: completion)
        } else {
            update()
            completion?()
        }
        guard frame.height != targetHeight else { return }
        frame.size.height = targetHeight
        heightDidChange?(targetHeight, animateWindow)
    }
}

final class SettingsView: NSView {
    private let scroll = NSScrollView()
    var page: SettingsPage? {
        get { scroll.documentView as? SettingsPage }
        set {
            scroll.documentView = newValue
            newValue?.scroll(.zero)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .automatic
        scroll.horizontalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        FanitoSettingsTheme.background.setFill()
        bounds.fill()
        FanitoSettingsTheme.border.setFill()
        NSRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
    }
}
