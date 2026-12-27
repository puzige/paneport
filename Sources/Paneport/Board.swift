import Cocoa
import MetalKit
import RFBProtocol
import rootshellVNC

@MainActor final class Board: MTKView {
    let remoteID: String
    let number: UInt32
    let pid: Int32
    let viewOnly: Bool
    private weak var owner: Session?
    private let session: VNCSession
    private let feed: WindowFeed
    private let presenter: PopupPresenter
    private var layoutState: PopupLayout?
    private let composer: InputComposer?
    private var directInput: Bool { composer != nil }
    private let nativeInput: Bool
    private var scrolling = false
    private var popupBlocked = true
    private var click: (point: NSPoint, count: Int, mods: Int)?
    private var clicked = false
    private var anchor = NSPoint(x: 20, y: 62)
    private lazy var preedit = InputLabel()
    private lazy var warning = InputLabel()
    private var waitingForInput = false
    private var hoverArea: NSTrackingArea?
    private var hoverPoint: NSPoint?
    private var hoverGeneration = 0
    private var cursor: NSCursor = .arrow
    private var lastCursorImage: CGImage?
    private var cursorHotspot = CGPoint.zero
    var hasPopups: Bool { layoutState?.popups.isEmpty == false }
    private let ci: CIContext
    private let queue: MTLCommandQueue

    init?(state: RemoteWindow, owner: Session, session: VNCSession, endpoint: Endpoint) {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else {
            return nil
        }
        self.remoteID = state.id
        self.number = state.number
        self.pid = state.pid
        self.viewOnly = state.viewOnly == true
        self.nativeInput = owner.nativeInput && state.viewOnly != true
        self.owner = owner
        self.session = session
        self.feed = WindowFeed(endpoint: endpoint)
        self.presenter = PopupPresenter(endpoint)
        self.composer = owner.directInput && state.viewOnly != true ? InputComposer() : nil
        self.ci = CIContext(mtlDevice: gpu, options: [.cacheIntermediates: false])
        self.queue = queue
        super.init(frame: NSRect(origin: .zero, size: state.box.rect.size), device: gpu)
        isPaused = true
        enableSetNeedsDisplay = false
        framebufferOnly = false
        autoResizeDrawable = false
        colorPixelFormat = .bgra8Unorm
        if !viewOnly && !nativeInput {
            layer?.cornerRadius = 11
            layer?.masksToBounds = true
            addToolTip(Self.controls, owner: self, userData: nil)
        }
        composer?.commit = { [weak self] text in self?.commitText(text) }
        composer?.display = { [weak self] text in
            guard let self else { return }
            self.preedit.show(text, in: self, at: self.anchor)
        }
        composer?.screenRect = { [weak self] in
            guard let self, let window = self.window else { return .zero }
            let rect = self.preedit.superview != nil ? self.preedit.frame :
                NSRect(origin: self.anchor, size: NSSize(width: 1, height: 18))
            return window.convertToScreen(self.convert(rect, to: nil))
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    // Both the normal traffic lights and the screen-sharing badge belong
    // to the local window menu, even when the remote theme changes.
    private static let controls = NSRect(x: 0, y: 0, width: 88, height: 40)

    override var inputContext: NSTextInputContext? { composer?.context }
    var enabled = false
    var ready = false
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var box = CGRect.zero
    var last: CVPixelBuffer?
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    var streamSize = CGSize.zero
    var startDue = Date.distantFuture
    var waitingSince = Date.distantFuture
    var attempts = 0
    var offset: Int?
    func stop() {
        resetDirectInput()
        releaseButtons()
        presenter.stop()
        layoutState = nil
        feed.stop()
        enabled = false
        ready = false
        last = nil
        startDue = .distantFuture
        waitingSince = .distantFuture
    }
    func configure(_ state: RemoteWindow) {
        let size = state.box.rect.size
        popupBlocked = state.popups?.isEmpty != true
        if directInput && (box != state.box.rect || popupBlocked) { resetDirectInput() }
        if streamSize != size {
            let initial = !ready
            feed.stop()
            enabled = false
            attempts = 0
            waitingSince = .distantFuture
            streamSize = size
            startDue = Date().addingTimeInterval(initial ? 0 : 0.14)
        }
        box = state.box.rect
        ready = true
        guard !viewOnly, !nativeInput else { return }
        let next = PopupLayout(state)
        remoteFocus = next.active
        if !remoteFocus || (pressed != nil && layoutState?.popups != next.popups) {
            releaseButtons()
        }
        layoutState = next
        presenter.update(next, board: self)
        if !directInput, lastCursorImage != nil || session.remoteCursor != nil { updateRemoteCursor() }
    }
    func resignInput() {
        resetDirectInput()
        releaseButtons()
        presenter.stop()
        localAction = 0
    }
    func expirePopups() { presenter.expire() }
    func startIfNeeded() {
        if Date().timeIntervalSince(waitingSince) > 8 {
            retry()
            return
        }
        guard Date() >= startDue, desired == nil else { return }
        startDue = .distantFuture
        waitingSince = Date()
        let width = Int(streamSize.width) * 2
        let height = Int(streamSize.height) * 2
        feed.start(
            id: number, pid: pid, width: width, height: height,
            onFrame: { [weak self] pixel in
                guard let self, self.ready else { return }
                self.show(pixel)
            }, onFailure: { [weak self] in self?.retry() })
    }
    func retry() {
        resetDirectInput()
        presenter.stop()
        feed.stop()
        if viewOnly || nativeInput { last = nil }
        enabled = false
        waitingSince = .distantFuture
        attempts += 1
        if attempts <= 2 {
            startDue = Date().addingTimeInterval(0.4)
        } else {
            owner?.mappingFailed("无法接收画面，请检查远端采集程序和录屏权限。")
        }
    }
    func show(_ b: CVPixelBuffer, redraw: Bool = false) {
        guard ready, window?.backingScaleFactor == 2 else { return }
        guard !bounds.isEmpty else { return }
        if last === b && !redraw { return }
        guard let surface = layer as? CAMetalLayer else { return }
        // Paused MTKView does not propagate the new size to nextDrawable().
        if surface.drawableSize != drawableSize { surface.drawableSize = drawableSize }
        guard let drawable = surface.nextDrawable(), let cmd = queue.makeCommandBuffer() else { return }
        let img = CIImage(cvPixelBuffer: b)
        let roi = img.extent
        guard !roi.isEmpty, drawable.texture.width > 0, drawable.texture.height > 0 else { return }
        let matchesStream = roi.width == streamSize.width * 2 && roi.height == streamSize.height * 2
        guard matchesStream || (redraw && !viewOnly && !nativeInput) else { return }
        last = b
        let scale = CGAffineTransform(
            scaleX: CGFloat(drawable.texture.width) / roi.width,
            y: CGFloat(drawable.texture.height) / roi.height)
        let preview = img.transformed(by: scale)
        ci.render(
            preview, to: drawable.texture, commandBuffer: cmd, bounds: preview.extent,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        cmd.present(drawable)
        cmd.commit()
        if !redraw { waitingSince = .distantFuture }
        if !viewOnly && !redraw && !enabled && (nativeInput || roi.size == drawableSize) {
            enabled = true
            confirmedInputState()
        }
    }
    func point(_ e: NSEvent) -> (UInt16, UInt16)? {
        guard let layoutState, let origin = e.window else { return nil }
        let source: RemotePopup?
        let target: CGPoint
        if origin === window {
            let p = convert(e.locationInWindow, from: nil)
            guard bounds.contains(p), !Self.controls.contains(p) else { return nil }
            source = nil
            target = CGPoint(x: box.minX + p.x, y: box.minY + p.y)
        } else {
            guard let item = presenter.source(origin), let view = origin.contentView else { return nil }
            let p = view.convert(e.locationInWindow, from: nil)
            guard view.bounds.contains(p), presenter.accepts(origin, at: p) else { return nil }
            source = item
            target = CGPoint(x: item.box.rect.minX + p.x, y: item.box.rect.minY + p.y)
        }
        guard layoutState.permits(target, source: source, visible: source != nil) else { return nil }
        return (UInt16(target.x * 2), UInt16(target.y * 2))
    }
    func popupDown(_ event: NSEvent, mask: UInt8) {
        guard !directInput else { inputFailed("请在内嵌桌面操作弹窗。"); return }
        releaseButtons()
        pointer(event, mask)
    }
    func popupDrag(_ event: NSEvent) {
        if pressed != nil { pointer(event, 1) }
    }
    private var pressed: (UInt16, UInt16)?
    private func pointer(_ event: NSEvent, _ mask: UInt8) {
        guard !directInput, canSend, let (x, y) = point(event) else { return }
        if mask != 0 { pressed = (x, y) }
        session.sendPointerEvent(buttonMask: mask, x: x, y: y)
    }

    // Always release the last forwarded button, even if focus or size
    // changed during a drag or the pointer left the mapped surface.
    func releaseButtons(_ event: NSEvent? = nil) {
        forwarding = false
        guard !directInput, let previous = pressed else { return }
        pressed = nil
        let (x, y) = canSend ? event.flatMap(point) ?? previous : previous
        session.sendPointerEvent(buttonMask: 0, x: x, y: y)
        if hasPopups, event != nil { owner?.recheckAfterMenu() }
    }

    var localAction = 0
    var start = NSPoint.zero, initial = NSRect.zero
    var zoomBack: NSRect?
    var forwarding = false
    var remoteFocus = false
    var desired: CGSize?
    var canSend: Bool {
        !viewOnly && enabled && (directInput ? NSApp.isActive && window?.firstResponder === self : remoteFocus)
            && desired == nil && offset == nil && (nativeInput || bounds.size == box.size)
            && window?.isKeyWindow == true && owner?.allowsInput(self) == true
    }

    // Events start in the fitted local view. Validate controls in the remote
    // window's own coordinate space, not the synthetic desktop or title bar.
    private func targetPoint(_ point: NSPoint) -> NSPoint? {
        guard let target = MirrorInput.contentPoint(point, in: bounds, size: box.size),
              !Self.controls.contains(target) else { return nil }
        return target
    }

    func permits(_ action: MirrorInput) -> Bool {
        guard directInput, !popupBlocked else { return false }
        switch action {
        case .key, .text: return clicked
        case .scroll where !nativeInput: return false
        case let .hover(x, y), let .scroll(x, y, _, _), let .click(x, y, _, _, _):
            let p = NSPoint(x: x, y: y)
            return CGRect(origin: .zero, size: box.size).contains(p) && !Self.controls.contains(p)
        }
    }

    private func resetDirectInput() {
        guard directInput else { return }
        endHover()
        owner?.cancelInput(self)
        click = nil
        scrolling = false
        clicked = false
        composer?.discard()
    }

    override func resignFirstResponder() -> Bool {
        resetDirectInput()
        return super.resignFirstResponder()
    }

    func inputFailed(_ message: String) {
        resetDirectInput()
        showInputHint(message)
    }

    private func waitForInput() {
        let message: String
        if !enabled || desired != nil || offset != nil || (!nativeInput && box.size != bounds.size) {
            message = "正在更新窗口，请稍后重试。"
        } else if !NSApp.isActive || window?.isKeyWindow != true || window?.firstResponder !== self {
            message = "请先点选此窗口。"
        } else {
            message = "正在确认远端窗口，请稍后重试。"
        }
        inputFailed(message)
        waitingForInput = true
    }

    func confirmedInputState() {
        if waitingForInput && canSend { inputAccepted() }
    }

    private func showInputHint(_ message: String) {
        waitingForInput = false
        guard warning.superview == nil || warning.stringValue != message else { return }
        warning.show(message, in: self, at: NSPoint(x: 14, y: bounds.height - 42))
    }

    func inputAccepted() {
        waitingForInput = false
        if warning.superview != nil { warning.removeFromSuperview() }
    }

    // The labels never take keyboard focus. Consume clicks on the labels
    // locally, so they cannot hit a page control hidden beneath them.
    private func overLabel(_ p: NSPoint) -> Bool {
        (warning.superview != nil && warning.frame.contains(p)) ||
            (preedit.superview != nil && preedit.frame.contains(p))
    }

    private func beginClick(_ event: NSEvent) {
        click = nil
        guard event.window === window else { return }
        let p = convert(event.locationInWindow, from: nil)
        let covered = overLabel(p)
        composer?.discard()
        if covered { warning.removeFromSuperview(); return }
        guard targetPoint(p) != nil else { return }
        guard !event.modifierFlags.contains(.control) else {
            showInputHint("如需使用右键菜单，请切换到内嵌桌面。")
            return
        }
        guard canSend else { waitForInput(); return }
        guard !popupBlocked else { inputFailed("请在内嵌桌面操作弹窗。"); return }
        click = (p, min(3, max(1, event.clickCount)), RemoteKeys.modifiers(event.modifierFlags))
    }

    private func endClick(_ event: NSEvent) {
        guard let pending = click else { return }
        click = nil
        guard event.window === window, event.buttonNumber == 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p), hypot(p.x - pending.point.x, p.y - pending.point.y) <= 3,
              let target = targetPoint(pending.point) else {
            showInputHint("如需拖动内容，请切换到内嵌桌面。")
            return
        }
        clicked = pending.mods & 8 == 0
        anchor = NSPoint(x: pending.point.x, y: pending.point.y + 16)
        owner?.enqueue(.click(x: Int(target.x), y: Int(target.y), button: 0,
                              count: pending.count, mods: pending.mods), for: self)
    }
    // Sample only a narrow strip of the already decoded tab bar, on mouse-down.
    // Keep tabs, their close icons and the add button interactive.
    func emptyTabStrip(_ p: NSPoint) -> Bool {
        guard p.y >= 11, p.y < 39, p.x > 100, p.x < bounds.width - 47, let last, canSend else {
            return false
        }
        let img = CIImage(cvPixelBuffer: last)
        let width = Int((bounds.width - p.x - 14) * 2)
        let r = CGRect(
            x: floor((p.x - 5) * 2), y: img.extent.height - 54, width: CGFloat(width), height: 26)
        guard img.extent.contains(r) else { return false }
        var bytes = [UInt8](repeating: 0, count: width * 26 * 4)
        bytes.withUnsafeMutableBytes { ptr in
            ci.render(
                img, toBitmap: ptr.baseAddress!, rowBytes: width * 4, bounds: r, format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        for i in stride(from: 4, to: bytes.count, by: 4) {
            for c in 0..<3 where abs(Int(bytes[i + c]) - Int(bytes[c])) > 20 { return false }
        }
        return true
    }
    @objc func closeMirror() { window?.close() }
    @objc func minimizeMirror() { window?.miniaturize(nil) }
    @objc func zoomMirror() { zoomLocal() }
    @objc func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
        userData: UnsafeMutableRawPointer?
    ) -> String { "本地窗口操作" }
    func controlMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [
            ("最小化", #selector(minimizeMirror)), ("缩放", #selector(zoomMirror)),
            ("关闭本地映射", #selector(closeMirror)),
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }
    func region(_ p: NSPoint) -> Int {
        let e =
            (p.x < 6 ? 1 : p.x >= bounds.width - 6 ? 2 : 0)
            | (p.y < 5 ? 4 : p.y >= bounds.height - 6 ? 8 : 0)
        if e != 0 { return e }
        if Self.controls.contains(p) { return 17 }
        if p.y < 11 { return 16 }
        if !remoteID.hasPrefix("w"), (p.y < 39 && p.x > bounds.width - 47) || emptyTabStrip(p) { return 16 }
        return 0
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        guard !viewOnly, !nativeInput else { return }
        for x in [CGFloat(0), bounds.width - 6] {
            addCursorRect(NSRect(x: x, y: 0, width: 6, height: bounds.height), cursor: .resizeLeftRight)
        }
        for y in [CGFloat(0), bounds.height - 6] {
            addCursorRect(NSRect(x: 0, y: y, width: bounds.width, height: 6), cursor: .resizeUpDown)
        }
    }
    func zoomLocal() {
        guard !viewOnly, !nativeInput, let w = window, let screen = w.screen else { return }
        if let back = zoomBack {
            zoomBack = nil
            w.setFrame(back, display: true)
        } else {
            zoomBack = w.frame
            let area = screen.visibleFrame
            let width = min(w.maxSize.width, area.width)
            let height = min(w.maxSize.height, area.height)
            w.setFrame(
                NSRect(
                    x: round(area.midX - width / 2), y: round(area.midY - height / 2), width: width,
                    height: height), display: true)
        }
    }
    override func mouseDown(with e: NSEvent) {
        if viewOnly {
            window?.makeKeyAndOrderFront(nil)
            window?.performDrag(with: e)
            return
        }
        endHover()
        releaseButtons()
        click = nil
        guard let w = window else { return }
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(self)
        if nativeInput { beginClick(e); return }
        let p = convert(e.locationInWindow, from: nil)
        localAction = region(p)
        if e.modifierFlags.contains(.option) && p.y < 40 { localAction = 16 }
        if localAction == 16 && e.clickCount == 2 {
            zoomLocal()
            return
        }
        if localAction > 0 {
            start = w.convertPoint(toScreen: e.locationInWindow)
            initial = w.frame
            return
        }
        if directInput { beginClick(e); return }
        if overLabel(p) { inputAccepted(); return }
        inputAccepted()
        if !canSend {
            owner?.requestFocus(self)
            return
        }
        pointer(e, 1)
        forwarding = pressed != nil
    }
    func drag(to screen: NSPoint) {
        guard let w = window else { return }
        let dx = round(screen.x - start.x)
        let dy = round(screen.y - start.y)
        if localAction == 16 {
            w.setFrameOrigin(NSPoint(x: initial.minX + dx, y: initial.minY + dy))
            return
        }
        guard localAction > 0 && localAction < 16 else { return }
        let left = localAction & 1 != 0
        let top = localAction & 4 != 0
        let width = min(
            w.maxSize.width,
            max(w.minSize.width, initial.width + (left ? -dx : localAction & 2 != 0 ? dx : 0)))
        let height = min(
            w.maxSize.height,
            max(w.minSize.height, initial.height + (top ? dy : localAction & 8 != 0 ? -dy : 0)))
        zoomBack = nil
        w.setFrame(
            NSRect(
                x: left ? initial.maxX - width : initial.minX,
                y: top ? initial.minY : initial.maxY - height, width: width, height: height), display: true)
    }
    override func mouseDragged(with e: NSEvent) {
        if directInput && click != nil {
            click = nil
            showInputHint("如需拖动内容，请切换到内嵌桌面。")
            return
        }
        if forwarding {
            pointer(e, 1)
        } else if let w = window {
            drag(to: w.convertPoint(toScreen: e.locationInWindow))
        }
    }
    override func mouseUp(with e: NSEvent) {
        defer {
            localAction = 0
            forwarding = false
        }
        if directInput && click != nil { endClick(e); return }
        if forwarding {
            releaseButtons(e)
            return
        }
        guard localAction >= 17, region(convert(e.locationInWindow, from: nil)) == localAction else {
            return
        }
        controlMenu().popUp(positioning: nil, at: NSPoint(x: 10, y: 34), in: self)
    }
    override func rightMouseDown(with e: NSEvent) {
        guard !viewOnly else { return }
        endHover()
        click = nil
        if !nativeInput && Self.controls.contains(convert(e.locationInWindow, from: nil)) {
            controlMenu().popUp(positioning: nil, at: NSPoint(x: 10, y: 34), in: self)
            return
        }
        if directInput {
            showInputHint("如需使用右键菜单，请切换到内嵌桌面。")
        } else { pointer(e, 4) }
    }
    override func rightMouseUp(with e: NSEvent) { releaseButtons(e) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard !viewOnly else { return }
        if let hoverArea { removeTrackingArea(hoverArea) }
        // Track both input routes. The foreground route uses the VNC cursor shape.
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp,
            .mouseMoved, .mouseEnteredAndExited, .cursorUpdate], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    private func remoteContent(_ p: NSPoint) -> Bool {
        bounds.insetBy(dx: 6, dy: 6).contains(p) && targetPoint(p) != nil && !overLabel(p)
    }

    private var pointerIsHere: Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        return NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    var canHover: Bool {
        directInput && enabled && ready && NSApp.isActive && !popupBlocked &&
            desired == nil && offset == nil && (nativeInput || bounds.size == box.size) &&
            localAction == 0 && click == nil && hoverPoint != nil && pointerIsHere
    }

    private func endHover() {
        guard hoverPoint != nil else { return }
        hoverPoint = nil
        hoverGeneration &+= 1
        owner?.cancelHover(self)
        if cursor !== NSCursor.arrow && pointerIsHere { NSCursor.arrow.set() }
        cursor = .arrow
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === hoverArea {
            endHover()
            lastCursorImage = nil
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === hoverArea { mouseMoved(with: event) }
    }

    override func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !directInput && remoteContent(p) { updateRemoteCursor() }
        else if directInput && remoteContent(p) { cursor.set() }
        else { super.cursorUpdate(with: event) }
    }

    private func lookupCursor(_ point: NSPoint, retry: Bool) {
        guard let target = targetPoint(point) else { return }
        let generation = hoverGeneration
        owner?.hover(x: Int(target.x), y: Int(target.y), for: self) { [weak self] shape in
            guard let self, self.hoverGeneration == generation, self.hoverPoint == point, self.canHover,
                  let w = self.window else { return }
            let current = self.convert(w.mouseLocationOutsideOfEventStream, from: nil)
            guard self.remoteContent(current), abs(point.x - current.x) < 2, abs(point.y - current.y) < 2 else { return }
            switch shape {
            case "hand": self.cursor = .pointingHand
            case "text": self.cursor = .iBeam
            case "crosshair": self.cursor = .crosshair
            default: self.cursor = .arrow
            }
            self.cursor.set()
            // The first hit test can precede the accessibility tree becoming ready.
            if retry && shape == "arrow" {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(125)) { [weak self] in
                    guard let self, self.hoverGeneration == generation, self.canHover else { return }
                    self.lookupCursor(point, retry: false)
                }
            }
        }
    }

    // Use only a cursor returned by the same authenticated foreground
    // session. Do not install remote cursor images over local window chrome.
    private func updateRemoteCursor() {
        guard !directInput, canSend, pointerIsHere, let window, pressed == nil else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let target = CGPoint(x: box.minX + point.x, y: box.minY + point.y)
        guard remoteContent(point), layoutState?.permits(target, source:nil, visible:false) == true,
              let shape = session.remoteCursor, (1...256).contains(shape.width), (1...256).contains(shape.height),
              (0..<shape.width).contains(shape.hotspotX), (0..<shape.height).contains(shape.hotspotY) else {
            if lastCursorImage != nil { NSCursor.arrow.set(); lastCursorImage = nil }
            return
        }
        let scale = window.backingScaleFactor
        let hot = NSPoint(x: CGFloat(shape.hotspotX) / scale, y: CGFloat(shape.hotspotY) / scale)
        if lastCursorImage !== shape.image || cursorHotspot != hot {
            lastCursorImage = shape.image
            cursorHotspot = hot
            let size = NSSize(width: CGFloat(shape.width) / scale, height: CGFloat(shape.height) / scale)
            cursor = NSCursor(image: NSImage(cgImage: shape.image, size: size), hotSpot: hot)
        }
        cursor.set()
    }

    override func mouseMoved(with e: NSEvent) {
        if !directInput {
            if pressed == nil, e.window === window {
                pointer(e, 0)
                updateRemoteCursor()
            }
            return
        }
        guard e.window === window else { endHover(); return }
        let p = convert(e.locationInWindow, from: nil)
        guard remoteContent(p), NSEvent.pressedMouseButtons == 0 else { endHover(); return }
        hoverPoint = p
        hoverGeneration &+= 1
        guard canHover else { endHover(); return }
        lookupCursor(p, retry: true)
    }
    override func scrollWheel(with e: NSEvent) {
        if nativeInput {
            click = nil
            guard e.window === window, canSend, !popupBlocked else { scrolling = false; return }
            // Discard momentum after a focus change or cancelled gesture.
            if e.phase.contains(.began) { scrolling = true }
            if e.phase.contains(.cancelled) || e.momentumPhase.contains(.ended) {
                scrolling = false
                return
            }
            guard e.momentumPhase.isEmpty || scrolling else { return }
            let local = convert(e.locationInWindow, from: nil)
            guard !overLabel(local), let point = targetPoint(local) else { scrolling = false; return }
            func points(_ value: CGFloat) -> Int {
                guard value.isFinite, value != 0 else { return 0 }
                let delta = e.hasPreciseScrollingDeltas ? value : value * 16
                return Int(max(-2048, min(2048, delta.rounded(.awayFromZero))))
            }
            let dx = points(e.scrollingDeltaX), dy = points(e.scrollingDeltaY)
            guard dx != 0 || dy != 0 else { return }
            owner?.enqueue(.scroll(x:Int(point.x), y:Int(point.y), dx:dx, dy:dy), for:self)
            return
        }
        if directInput {
            click = nil
            if e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 {
                showInputHint("如需滚动，请切换到内嵌桌面。")
            }
            return
        }
        guard canSend else { return }
        guard let (x, y) = point(e) else { return }
        session.sendScrollEvent(
            AppleScrollEvent(
                deltaY: Int16(clamping: Int(e.deltaY)), pointDeltaX: Int32(e.scrollingDeltaX),
                pointDeltaY: Int32(e.scrollingDeltaY), x: x, y: y))
    }
    private var canType: Bool {
        guard let state = layoutState, state.keyboard else { return false }
        return !hasPopups || presenter.allVisible
    }
    // A scoped, content-free description for assistive tools. A connected
    // video feed alone does not mean the window is safe to type into.
    var inputStatus: String {
        if viewOnly { return last == nil ? "正在同步只读画面" : "只读" }
        if !ready || !enabled || desired != nil || offset != nil { return "正在同步窗口画面" }
        if window?.isKeyWindow != true { return "点选窗口以操作" }
        if window?.firstResponder !== self { return "窗口尚未获得键盘焦点" }
        if !canSend { return "正在核对远端窗口焦点" }
        if directInput { return clicked ? "后台输入已就绪" : "请先点击输入位置" }
        if !canType { return "远端浮窗或遮挡尚未确认，请切换到内嵌桌面" }
        return "键盘与鼠标已就绪"
    }

    func tap(_ k: UInt32, _ mods: [UInt32] = []) {
        // Permit Esc to dismiss a confirmed Chrome menu even if its frame
        // couldn't be captured. Don't type into an unseen dialog.
        guard !viewOnly, !directInput else { return }
        guard canSend else { waitForInput(); return }
        guard canType || (k == 0xff1b && mods.isEmpty && hasPopups) else {
            showInputHint(inputStatus)
            return
        }
        inputAccepted()
        for m in mods { session.sendKeyEvent(downFlag: true, key: m) }
        session.sendKeyEvent(downFlag: true, key: k)
        session.sendKeyEvent(downFlag: false, key: k)
        for m in mods.reversed() { session.sendKeyEvent(downFlag: false, key: m) }
        if hasPopups, k == 0xff1b || k == 0xff0d { owner?.recheckAfterMenu() }
    }
    @objc func switchRemoteInputSource(_ sender: Any?) {
        guard !directInput, canSend, canType, window?.isKeyWindow == true else { return }
        tap(32, [0xffe3])
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard !viewOnly, window?.firstResponder === self, !(e.keyCode == 31 && e.modifierFlags.contains(.shift)),
            e.modifierFlags.contains(.command),
            RemoteKeys.chord(e) != nil
        else { return false }
        keyDown(with: e)
        return true
    }
    override func keyDown(with e: NSEvent) {
        guard !viewOnly else { return }
        if let composer {
            guard canSend else { waitForInput(); return }
            guard !popupBlocked else { inputFailed("请在内嵌桌面操作弹窗。"); return }
            guard clicked else { inputFailed("请先点击目标输入框，再输入。"); return }
            let shortcut = !e.modifierFlags.intersection([.command, .control, .option]).isEmpty
            if !shortcut {
                if composer.hasMarkedText() {
                    _ = composer.context.handleEvent(e)
                    return
                }
                if let code = RemoteKeys.symbols[e.keyCode], code < 128 {
                    if !composer.context.handleEvent(e), !composer.hasMarkedText(),
                       let text = e.characters, !text.isEmpty { commitText(text) }
                    return
                }
            }
            guard RemoteKeys.chord(e) != nil else { return }
            composer.discard()
            owner?.enqueue(.key(code: Int(e.keyCode), mods: RemoteKeys.modifiers(e.modifierFlags)), for: self)
            return
        }
        guard let (symbol, mods) = RemoteKeys.chord(e) else { return }
        tap(symbol, mods)
    }
    private func commitText(_ text: String) {
        guard directInput, clicked else { return }
        guard canSend, !popupBlocked else { inputFailed("画面已变化，请确认后重试。"); return }
        if let message = InputComposer.issue(with: text) {
            showInputHint(message)
            return
        }
        owner?.enqueue(.text(text), for: self)
    }
    // tap already sends the release, including for repeated keyDown events.
    override func keyUp(with e: NSEvent) {}
}
final class MirrorWindow: NSWindow {
    override func accessibilityHelp() -> String? {
        (contentView as? Board)?.inputStatus ?? super.accessibilityHelp()
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
