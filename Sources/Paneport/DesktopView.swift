import CoreGraphics

/// Both the video layer and RFB input use this rectangle in flipped AppKit points.
struct DesktopGeometry {
    let pixels: CGSize
    let viewport: CGRect

    init?(pixels: CGSize, bounds: CGRect) {
        guard pixels.width >= 1, pixels.height >= 1,
              pixels.width <= CGFloat(UInt16.max), pixels.height <= CGFloat(UInt16.max),
              !bounds.isEmpty, !bounds.isInfinite, bounds.width.isFinite, bounds.height.isFinite
        else { return nil }
        self.pixels = pixels
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        viewport = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
    }

    func position(_ point: CGPoint, dragging: Bool = false) -> (UInt16, UInt16)? {
        guard point.x.isFinite, point.y.isFinite, dragging || viewport.contains(point) else { return nil }
        func pixel(_ value: CGFloat, span: CGFloat, count: CGFloat) -> UInt16 {
            UInt16(max(0, min(count - 1, value * count / span)))
        }
        return (pixel(point.x - viewport.minX, span: viewport.width, count: pixels.width),
                pixel(point.y - viewport.minY, span: viewport.height, count: pixels.height))
    }
}

#if !DESKTOP_GEOMETRY_TESTS
import AppKit
import CoreVideo
import RFBProtocol
import rootshellVNC

@MainActor final class DesktopView: NSView {
    private let session: VNCSession
    private let pixels: CGSize
    private var geometry: DesktopGeometry?
    private var stopped = false
    private var buttons: UInt8 = 0
    private var lastPointer: (UInt16, UInt16) = (0, 0)
    private var heldKeys: [UInt16: UInt32] = [:]
    private var modifiers: [UInt32] = []

    init?(session: VNCSession) {
        guard let frame = session.videoBandRenderer.latestComposedFrame else { return nil }
        pixels = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        guard let layer else { return nil }
        layer.backgroundColor = NSColor.black.cgColor
        // The decoder already enqueues each composed frame on this display layer.
        // Reparent it without another timer, pixel readback or presentation pass.
        layer.addSublayer(session.videoBandRenderer.containerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !stopped }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var inputContext: NSTextInputContext? { nil }

    override func layout() {
        super.layout()
        updatePresentation()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { releaseInput() }
        updatePresentation()
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updatePresentation()
    }
    private func updatePresentation() {
        let renderer = session.videoBandRenderer
        guard !stopped, let layer, renderer.containerLayer.superlayer === layer else { return }
        geometry = DesktopGeometry(pixels: pixels, bounds: bounds)
        guard let geometry else { releaseInput(); return }
        if let window { renderer.setPixelScale(window.backingScaleFactor) }
        // Supplying the exact fit also prevents the renderer stretching near-matching aspect ratios.
        renderer.setViewBounds(geometry.viewport)
    }

    func stop() {
        releaseInput()
        stopped = true
        let surface = session.videoBandRenderer.containerLayer
        if surface.superlayer === layer { surface.removeFromSuperlayer() }
    }

    private var canSend: Bool {
        guard !stopped, window?.isKeyWindow == true, window?.firstResponder === self,
              session.connectionState.isConnected, session.isHighPerformanceMode,
              !session.videoBandRenderer.isPresentationSuspended,
              let frame = session.videoBandRenderer.latestComposedFrame else { return false }
        return CGFloat(CVPixelBufferGetWidth(frame)) == pixels.width &&
               CGFloat(CVPixelBufferGetHeight(frame)) == pixels.height
    }

    override func resignFirstResponder() -> Bool {
        releaseInput()
        return super.resignFirstResponder()
    }

    func releaseInput() {
        if buttons != 0 { sendPointer(lastPointer, buttons: 0) }
        for key in heldKeys.values { session.sendKeyEvent(downFlag: false, key: key) }
        heldKeys.removeAll()
        setModifiers([])
    }

    private func point(_ event: NSEvent, dragging: Bool = false) -> (UInt16, UInt16)? {
        guard canSend else { return nil }
        return geometry?.position(convert(event.locationInWindow, from: nil), dragging: dragging)
    }

    private func sendPointer(_ p: (UInt16, UInt16), buttons: UInt8) {
        self.buttons = buttons
        lastPointer = p
        session.sendPointerEvent(buttonMask: buttons, x: p.0, y: p.1)
    }

    private func down(_ event: NSEvent, _ mask: UInt8) {
        window?.makeFirstResponder(self)
        guard let p = point(event) else { return }
        setModifiers(pointerModifiers(event.modifierFlags))
        sendPointer(p, buttons: buttons | mask)
    }

    private func drag(_ event: NSEvent) {
        guard buttons != 0, let p = point(event, dragging: true) else { return }
        sendPointer(p, buttons: buttons)
    }

    private func up(_ event: NSEvent, _ mask: UInt8) {
        guard buttons & mask != 0 else { return }
        sendPointer(point(event, dragging: true) ?? lastPointer, buttons: buttons & ~mask)
        if buttons == 0 && heldKeys.isEmpty { setModifiers([]) }
    }

    override func mouseMoved(with event: NSEvent) {
        if buttons == 0, let p = point(event) { sendPointer(p, buttons: 0) }
    }
    override func mouseDown(with event: NSEvent) { down(event, 1) }
    override func mouseUp(with event: NSEvent) { up(event, 1) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    override func rightMouseDown(with event: NSEvent) { down(event, 4) }
    override func rightMouseUp(with event: NSEvent) { up(event, 4) }
    override func rightMouseDragged(with event: NSEvent) { drag(event) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { down(event, 2) } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { up(event, 2) } }
    override func otherMouseDragged(with event: NSEvent) { if event.buttonNumber == 2 { drag(event) } }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = point(event) else { return }
        session.sendScrollEvent(AppleScrollEvent(
            deltaX: Int16(clamping: Int(event.deltaX)), deltaY: Int16(clamping: Int(event.deltaY)),
            pointDeltaX: Int32(clamping: Int(event.scrollingDeltaX)),
            pointDeltaY: Int32(clamping: Int(event.scrollingDeltaY)), x: x, y: y))
    }

    private func pointerModifiers(_ flags: NSEvent.ModifierFlags) -> [UInt32] {
        var keys: [UInt32] = []
        if flags.contains(.control) { keys.append(0xffe3) }
        if flags.contains(.option) { keys.append(0xffe7) }
        if flags.contains(.shift) { keys.append(0xffe1) }
        if flags.contains(.command) { keys.append(0xffeb) }
        return keys
    }

    private func setModifiers(_ next: [UInt32]) {
        for key in modifiers.reversed() where !next.contains(key) { session.sendKeyEvent(downFlag: false, key: key) }
        for key in next where !modifiers.contains(key) { session.sendKeyEvent(downFlag: true, key: key) }
        modifiers = next
    }

    override func flagsChanged(with event: NSEvent) {
        guard canSend, buttons != 0 || !heldKeys.isEmpty else { return }
        setModifiers(pointerModifiers(event.modifierFlags))
    }

    private func tap(_ key: UInt32, _ mods: [UInt32]) {
        let previous = modifiers
        setModifiers(mods)
        session.sendKeyEvent(downFlag: true, key: key)
        session.sendKeyEvent(downFlag: false, key: key)
        setModifiers(previous)
    }

    @objc func switchRemoteInputSource(_ sender: Any?) {
        if canSend { tap(32, [0xffe3]) }
    }

    private func isLocalShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        return event.keyCode == 12 || event.keyCode == 43 ||
            (event.keyCode == 31 && event.modifierFlags.contains(.shift)) ||
            (event.keyCode == 3 && event.modifierFlags.contains(.control))
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard canSend, !isLocalShortcut(event), event.modifierFlags.contains(.command),
              let (key, mods) = RemoteKeys.chord(event) else { return false }
        // AppKit can consume the matching keyUp for menu equivalents.
        tap(key, mods)
        return true
    }
    override func keyDown(with event: NSEvent) {
        guard canSend, !isLocalShortcut(event), let (key, mods) = RemoteKeys.chord(event) else { return }
        if event.modifierFlags.contains(.command) { tap(key, mods); return }
        setModifiers(mods)
        heldKeys[event.keyCode] = key
        session.sendKeyEvent(downFlag: true, key: key)
    }
    override func keyUp(with event: NSEvent) {
        guard let key = heldKeys.removeValue(forKey: event.keyCode) else { return }
        session.sendKeyEvent(downFlag: false, key: key)
        if heldKeys.isEmpty && buttons == 0 { setModifiers([]) }
    }
}
#endif
