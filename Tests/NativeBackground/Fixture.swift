import AppKit

// Only this process receives input. Record delivery to the actual view, not
// the local event monitor or the sender's return value.
private func emit(_ line: String) {
    print(line)
    fflush(stdout)
}

private final class SampleView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { true }

    private func record(_ kind: String, _ event: NSEvent) {
        guard let window, event.window === window, window.windowNumber == event.windowNumber,
              bounds.contains(convert(event.locationInWindow, from: nil)) else {
            emit("invalid receiver")
            return
        }
        let x = event.locationInWindow.x, y = window.frame.height - event.locationInWindow.y
        let dx = kind == "wheel" ? event.scrollingDeltaX : 0
        let dy = kind == "wheel" ? event.scrollingDeltaY : 0
        guard [x, y, dx, dy].allSatisfy({ $0.isFinite && $0.rounded() == $0 }) else {
            emit("invalid coordinates")
            return
        }
        emit("\(kind) \(window.windowNumber) \(Int(x)) \(Int(y)) \(Int(dx)) \(Int(dy))")
    }

    override func scrollWheel(with event: NSEvent) { record("wheel", event) }
    override func mouseDown(with event: NSEvent) {
        NSApp.preventWindowOrdering()
        record("down", event)
    }
    override func mouseUp(with event: NSEvent) { record("up", event) }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
private var windows = [NSWindow]()
_ = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                           object: app, queue: .main) { _ in emit("activated") }
_ = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { _ in
    emit("unexpected keyboard input")
    return nil
}
DispatchQueue.main.async {
    for index in 0..<2 {
        let window = NSWindow(contentRect: NSRect(x: 90, y: 120, width: 600, height: 360),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
        window.title = "Overlap test \(index)"
        window.backgroundColor = index == 0 ? .systemTeal : .systemOrange
        window.contentView = SampleView(frame: window.contentView!.bounds)
        windows.append(window)
        window.orderBack(nil)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        emit("ready \(getpid()) \(windows[0].windowNumber) \(windows[1].windowNumber)")
    }
}
// Protect against a crashed or interrupted verifier.
DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
app.run()
