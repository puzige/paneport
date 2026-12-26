import Cocoa
import MetalKit
import RFBProtocol
import rootshellVNC

@MainActor final class Board: MTKView {
    let remoteID: String
    let number: UInt32
    let pid: Int32
    private weak var owner: Session?
    private let session: VNCSession
    private let feed: WindowFeed
    private let ci: CIContext
    private let queue: MTLCommandQueue

    init?(state: RemoteWindow, owner: Session, session: VNCSession, endpoint: Endpoint) {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue() else {
            return nil
        }
        self.remoteID = state.id
        self.number = state.number
        self.pid = state.pid
        self.owner = owner
        self.session = session
        self.feed = WindowFeed(endpoint: endpoint)
        self.ci = CIContext(mtlDevice: gpu, options: [.cacheIntermediates: false])
        self.queue = queue
        super.init(frame: NSRect(origin: .zero, size: state.box.rect.size), device: gpu)
        isPaused = true
        enableSetNeedsDisplay = false
        framebufferOnly = false
        autoResizeDrawable = false
        colorPixelFormat = .bgra8Unorm
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        addToolTip(Self.controls, owner: self, userData: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    // Both the normal traffic lights and the screen-sharing badge belong
    // to the local window menu, even when the remote theme changes.
    private static let controls = NSRect(x: 0, y: 0, width: 88, height: 40)

    override var inputContext: NSTextInputContext? { nil }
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
        releaseButtons()
        feed.stop()
        enabled = false
        ready = false
        last = nil
        startDue = .distantFuture
        waitingSince = .distantFuture
    }
    func configure(_ state: RemoteWindow) {
        let size = state.box.rect.size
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
        remoteFocus = state.focus && state.clear
        if !remoteFocus { releaseButtons() }
        ready = true
    }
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
                self.waitingSince = .distantFuture
                self.show(pixel)
            }, onFailure: { [weak self] in self?.retry() })
    }
    func retry() {
        feed.stop()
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
        if !enabled && roi.size == drawableSize && roi.width == streamSize.width * 2
            && roi.height == streamSize.height * 2
        {
            enabled = true
        }
    }
    func point(_ e: NSEvent) -> (UInt16, UInt16)? {
        let p = convert(e.locationInWindow, from: nil)
        guard !Self.controls.contains(p), bounds.contains(p), box.minX + p.x >= 0, box.minX + p.x < 1920
        else { return nil }
        return (
            UInt16((box.minX + max(0, min(box.width - 1, p.x))) * 2),
            UInt16((box.minY + max(0, min(box.height - 1, p.y))) * 2)
        )
    }
    private var pressed: (UInt16, UInt16)?
    private func pointer(_ event: NSEvent, _ mask: UInt8) {
        guard canSend, let (x, y) = point(event) else { return }
        if mask != 0 { pressed = (x, y) }
        session.sendPointerEvent(buttonMask: mask, x: x, y: y)
    }

    // Always release the last forwarded button, even if focus or size
    // changed during a drag or the pointer left the mapped surface.
    func releaseButtons(_ event: NSEvent? = nil) {
        forwarding = false
        guard let previous = pressed else { return }
        pressed = nil
        let (x, y) = canSend ? event.flatMap(point) ?? previous : previous
        session.sendPointerEvent(buttonMask: 0, x: x, y: y)
    }

    var localAction = 0
    var start = NSPoint.zero, initial = NSRect.zero
    var zoomBack: NSRect?
    var forwarding = false
    var remoteFocus = false
    var desired: CGSize?
    var canSend: Bool {
        enabled && remoteFocus && desired == nil && offset == nil && bounds.size == box.size
            && window?.isKeyWindow == true && owner?.allowsInput(self) == true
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
        if p.y < 11 || (p.y < 39 && p.x > bounds.width - 47) || emptyTabStrip(p) { return 16 }
        return 0
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        for x in [CGFloat(0), bounds.width - 6] {
            addCursorRect(NSRect(x: x, y: 0, width: 6, height: bounds.height), cursor: .resizeLeftRight)
        }
        for y in [CGFloat(0), bounds.height - 6] {
            addCursorRect(NSRect(x: 0, y: y, width: bounds.width, height: 6), cursor: .resizeUpDown)
        }
    }
    func zoomLocal() {
        guard let w = window, let screen = w.screen else { return }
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
        releaseButtons()
        guard let w = window else { return }
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(self)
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
        if Self.controls.contains(convert(e.locationInWindow, from: nil)) {
            controlMenu().popUp(positioning: nil, at: NSPoint(x: 10, y: 34), in: self)
            return
        }
        pointer(e, 4)
    }
    override func rightMouseUp(with e: NSEvent) { releaseButtons(e) }
    override func mouseMoved(with e: NSEvent) { if pressed == nil { pointer(e, 0) } }
    override func scrollWheel(with e: NSEvent) {
        guard canSend else { return }
        guard let (x, y) = point(e) else { return }
        session.sendScrollEvent(
            AppleScrollEvent(
                deltaY: Int16(clamping: Int(e.deltaY)), pointDeltaX: Int32(e.scrollingDeltaX),
                pointDeltaY: Int32(e.scrollingDeltaY), x: x, y: y))
    }
    func tap(_ k: UInt32, _ mods: [UInt32] = []) {
        guard canSend else { return }
        for m in mods { session.sendKeyEvent(downFlag: true, key: m) }
        session.sendKeyEvent(downFlag: true, key: k)
        session.sendKeyEvent(downFlag: false, key: k)
        for m in mods.reversed() { session.sendKeyEvent(downFlag: false, key: m) }
    }
    @objc func switchRemoteInputSource(_ sender: Any?) {
        guard canSend, window?.isKeyWindow == true else { return }
        tap(32, [0xffe3])
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, !(e.keyCode == 31 && e.modifierFlags.contains(.shift)),
            e.modifierFlags.contains(.command),
            RemoteKeys.chord(e) != nil
        else { return false }
        keyDown(with: e)
        return true
    }
    override func keyDown(with e: NSEvent) {
        guard canSend, let (symbol, mods) = RemoteKeys.chord(e) else { return }
        tap(symbol, mods)
    }
    // tap already sends the release, including for repeated keyDown events.
    override func keyUp(with e: NSEvent) {}
}
final class MirrorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
