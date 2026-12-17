import AppKit

/// 系统区里可拖动的块
enum SystemBlockID: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, network, storage, power

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .gpu: "display"
        case .network: "arrow.up.arrow.down"
        case .storage: "internaldrive"
        case .power: "battery.75percent"
        }
    }
}

/// 块顺序的存取：存成逗号分隔的 id，没存过的块按默认顺序补在后面
enum SystemBlockOrder {
    static func decode(_ stored: String) -> [SystemBlockID] {
        let ids = stored.split(separator: ",").map(String.init)
        var seen: Set<SystemBlockID> = []
        let known = ids.compactMap(SystemBlockID.init(rawValue:)).filter { seen.insert($0).inserted }
        return known + SystemBlockID.allCases.filter { !seen.contains($0) }
    }

    static func encode(_ order: [SystemBlockID]) -> String {
        order.map(\.rawValue).joined(separator: ",")
    }
}

extension SystemBlockID {
    var visibilityPreference: String {
        switch self {
        case .cpu: PreferenceKey.showCPU
        case .memory: PreferenceKey.showMemory
        case .gpu: PreferenceKey.showGPU
        case .network: PreferenceKey.showNetwork
        case .storage: PreferenceKey.showStorage
        case .power: PreferenceKey.showPower
        }
    }
}

/// 各块内缩 12pt，外框向两侧扩同样的距离，让图表与面板内容对齐。
final class SystemSection: NSView, NSDraggingSource {
    override var isFlipped: Bool { true }
    private static let dragType = NSPasteboard.PasteboardType("com.seaony.Fanito.system-block")
    private var blocks: [SystemBlockID: SystemBlockView] = [:]
    private var dragging: SystemBlockID?
    private var dragOrder: [SystemBlockID]?
    private var active = false
    private var storedOrder: [SystemBlockID] {
        SystemBlockOrder.decode(UserDefaults.standard.string(forKey: PreferenceKey.panelBlockOrder) ?? "")
    }

    init(monitor: SystemMonitor) {
        super.init(frame: NSRect(x: 0, y: 0, width: 368, height: 0))
        wantsLayer = true
        clipsToBounds = false
        registerForDraggedTypes([Self.dragType])
        for id in SystemBlockID.allCases {
            let block = SystemBlockView(id: id, monitor: monitor)
            addSubview(block)
            blocks[id] = block
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh(active: Bool) {
        self.active = active
        if !active {
            dragging = nil
            dragOrder = nil
        }
        reflow()
        for block in blocks.values {
            block.refresh(active: active && !block.isHidden && block.id != dragging)
        }
    }

    private func reflow(animated: Bool = false) {
        let visible = (dragOrder ?? storedOrder).filter {
            UserDefaults.standard.object(forKey: $0.visibilityPreference) as? Bool ?? true
        }
        let spacing: CGFloat = 8
        let height = SystemBlockView.height
        let width = (bounds.width + 24 - spacing) / 2
        let rows = (visible.count + 1) / 2
        let totalHeight = CGFloat(rows) * height + CGFloat(max(0, rows - 1)) * spacing
        if frame.height != totalHeight { setFrameSize(NSSize(width: bounds.width, height: totalHeight)) }
        for (id, block) in blocks {
            guard let index = visible.firstIndex(of: id) else {
                block.isHidden = true
                continue
            }
            block.isHidden = false
            block.ghost = id == dragging
            let next = NSRect(x: CGFloat(index % 2) * (width + spacing) - 12,
                              y: CGFloat(index / 2) * (height + spacing), width: width, height: height)
            guard next != block.frame else { continue }
            let origin = block.layer?.presentation()?.frame.origin ?? block.frame.origin
            block.frame = next
            guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { continue }
            let slide = CASpringAnimation(keyPath: "position")
            slide.isAdditive = true
            slide.fromValue = NSValue(point: NSPoint(x: origin.x - next.minX, y: origin.y - next.minY))
            slide.toValue = NSValue(point: .zero)
            slide.stiffness = 158
            slide.damping = 23
            slide.duration = 0.5
            block.layer?.add(slide, forKey: "reorder")
        }
    }

    func beginDrag(_ block: SystemBlockView, event: NSEvent) {
        guard active, dragging == nil, let preview = block.dragImage() else { return }
        let item = NSPasteboardItem()
        item.setString(block.id.rawValue, forType: Self.dragType)
        let drag = NSDraggingItem(pasteboardWriter: item)
        drag.setDraggingFrame(block.frame, contents: preview)
        dragging = block.id
        dragOrder = storedOrder
        for other in blocks.values { other.clearHover() }
        reflow()
        beginDraggingSession(with: [drag], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let dragging, var order = dragOrder, let source = order.firstIndex(of: dragging) else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        if let target = blocks.values.first(where: { !$0.isHidden && $0.frame.contains(point) }),
           let index = order.firstIndex(of: target.id), index != source {
            order.remove(at: source)
            order.insert(dragging, at: index)
            dragOrder = order
            reflow(animated: true)
        }
        return .move
    }

    /// 仅在本区松手时持久化。拖到外面或按 Esc 都会收到 ended 回调。
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let dragOrder else { return false }
        UserDefaults.standard.set(SystemBlockOrder.encode(dragOrder), forKey: PreferenceKey.panelBlockOrder)
        return true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = nil
        dragOrder = nil
        reflow(animated: true)
        refresh(active: active)
    }
}
