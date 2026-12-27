import AppKit

/// Child windows can extend beyond the mirrored content. They never take
/// keyboard focus away from the board, nor become floating utility panels.
@MainActor private final class PopupPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor private final class PopupCanvas: NSView {
    weak var board: Board?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseMoved(with event: NSEvent) { board?.mouseMoved(with: event) }
    override func mouseDown(with event: NSEvent) { board?.popupDown(event, mask: 1) }
    override func mouseUp(with event: NSEvent) { board?.releaseButtons(event) }
    override func mouseDragged(with event: NSEvent) { board?.popupDrag(event) }
    override func rightMouseDown(with event: NSEvent) { board?.popupDown(event, mask: 4) }
    override func rightMouseUp(with event: NSEvent) { board?.releaseButtons(event) }
    override func scrollWheel(with event: NSEvent) { board?.scrollWheel(with: event) }
}

@MainActor final class PopupPresenter {
    @MainActor private final class Slot {
        let item: RemotePopup
        var panel: PopupPanel?
        var pixels: PopupImage?
        var channel: LocalChannel?
        var lastShown = Date.distantPast
        var requested = Date.distantPast
        init(_ item: RemotePopup) { self.item = item }
    }

    private let endpoint: Endpoint
    private var slots = [Slot]()
    private var confirmed = Date.distantPast
    private var layout: PopupLayout?
    init(_ endpoint: Endpoint) { self.endpoint = endpoint }

    private func hide(_ slot: Slot) {
        if let panel = slot.panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            slot.panel = nil
            slot.pixels = nil
        }
    }

    func stop() {
        for slot in slots {
            slot.channel?.close()
            slot.channel = nil
            hide(slot)
        }
        slots.removeAll()
        layout = nil
    }

    func update(_ next: PopupLayout, board: Board) {
        guard !next.popups.isEmpty, endpoint.peerID != nil, board.window?.isKeyWindow == true,
              !board.inLiveResize, board.desired == nil, board.bounds.size == next.parent.size
        else { stop(); return }
        if next.parent != layout?.parent { stop() }
        if next.popups != layout?.popups {
            // Retain live ancestors while opening/closing submenus. A replacement
            // of the same ID with a new box must use a new request lifetime.
            for slot in slots where !next.popups.contains(slot.item) {
                slot.channel?.close()
                slot.channel = nil
                hide(slot)
            }
            slots = next.popups.map { item in slots.first { $0.item == item } ?? Slot(item) }
            if let parent = board.window { order(above: parent) }
        }
        layout = next
        confirmed = Date()
        refresh(board)
    }

    func expire() {
        if !slots.isEmpty && Date().timeIntervalSince(confirmed) >= 0.6 { stop() }
    }

    var allVisible: Bool {
        !slots.isEmpty && slots.allSatisfy {
            $0.panel?.isVisible == true && Date().timeIntervalSince($0.lastShown) < 0.6
        }
    }

    func source(_ window: NSWindow) -> RemotePopup? {
        guard Date().timeIntervalSince(confirmed) < 0.6 else { return nil }
        return slots.first {
            $0.panel === window && window.isVisible && Date().timeIntervalSince($0.lastShown) < 0.6
        }?.item
    }

    func accepts(_ window: NSWindow, at point: CGPoint) -> Bool {
        slots.first { $0.panel === window }?.pixels?.accepts(point) == true
    }

    private func refresh(_ board: Board) {
        guard let parent = board.window, let layout else { return }
        let now = Date()
        for slot in slots {
            if now.timeIntervalSince(slot.lastShown) >= 0.6 { hide(slot) }
            if let panel = slot.panel {
                let frame = layout.frame(slot.item, on: parent.frame)
                if panel.frame != frame { panel.setFrame(frame, display: true) }
            }
        }
        guard board.enabled, board.localAction == 0 else { return }
        // Bound concurrent PNG work even for deeply nested submenus.
        var available = 2 - slots.filter { $0.channel != nil }.count
        for slot in slots.sorted(by: { $0.requested < $1.requested }) where available > 0 {
            guard slot.channel == nil, now.timeIntervalSince(slot.requested) >= 0.065 else { continue }
            slot.requested = now
            let item = slot.item
            guard let channel = try? DeviceCenter.shared.open(endpoint, kind: "frame", number: item.number,
                                                              pid: board.pid) else { continue }
            available -= 1
            slot.channel = channel
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.55) { [weak channel] in channel?.close() }
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak slot, weak board] in
                let image = try? PopupImage.read(channel.read, for: item)
                channel.close()
                DispatchQueue.main.async { [weak self, weak slot, weak board] in
                    guard let self, let slot, slot.channel === channel else { return }
                    slot.channel = nil
                    guard let board, let parent = board.window, parent.isKeyWindow,
                          board.canSend, let layout = self.layout, let image,
                          Date().timeIntervalSince(slot.requested) < 0.6,
                          Date().timeIntervalSince(self.confirmed) < 0.6 else { return }
                    self.present(image, slot: slot, frame: layout.frame(item, on: parent.frame),
                                 board: board, parent: parent)
                }
            }
        }
    }

    private func present(_ image: PopupImage, slot: Slot, frame: CGRect, board: Board, parent: NSWindow) {
        let creating = slot.panel == nil
        let panel = slot.panel ?? PopupPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                            backing: .buffered, defer: false)
        if creating {
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.acceptsMouseMovedEvents = true
            panel.isExcludedFromWindowsMenu = true
            let view = PopupCanvas(frame: NSRect(origin: .zero, size: frame.size))
            view.layer = CALayer()
            view.wantsLayer = true
            view.board = board
            view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                                owner: view, userInfo: nil))
            panel.contentView = view
            slot.panel = panel
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.contentView?.layer?.contentsScale = 2
        panel.contentView?.layer?.contents = image.image
        slot.pixels = image
        CATransaction.commit()
        slot.lastShown = Date()
        if creating {
            parent.addChildWindow(panel, ordered: .above)
            order(above: parent)
        }
    }

    private func order(above parent: NSWindow) {
        // Frame responses may arrive in a different order from the menu stack.
        var below = parent.windowNumber
        for current in slots.reversed() {
            guard let child = current.panel else { continue }
            child.order(.above, relativeTo: below)
            below = child.windowNumber
        }
    }
}
