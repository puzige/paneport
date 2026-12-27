import AppKit

private func emit(_ value: String) {
    print(value)
    fflush(stdout)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
_ = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                           object: app, queue: .main) { _ in exit(6) }
// Only monitor the fixture's own events. Editing must use AX, not raw input.
_ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown,
    .rightMouseUp, .otherMouseDown, .otherMouseUp, .keyDown, .keyUp, .scrollWheel]) { _ in exit(7) }

let window = NSWindow(contentRect: NSRect(x: 80, y: 135, width: 640, height: 375),
                      styleMask: [.titled, .resizable, .closable, .miniaturizable],
                      backing: .buffered, defer: false)
let scroll = NSTextView.scrollableTextView()
let editor = scroll.documentView as! NSTextView
editor.isEditable = true
editor.isRichText = false
editor.font = .systemFont(ofSize: 22)
editor.string = ""
scroll.frame = window.contentView!.bounds
window.contentView = scroll
window.title = "Background editor test"

// Check the actual text view on request. Never send text to the verifier.
FileHandle.standardInput.readabilityHandler = { handle in
    let instruction = handle.availableData
    guard !instruction.isEmpty else { exit(0) }
    DispatchQueue.main.async {
        if instruction == Data([2]) {
            // Simulate an independent change after the remote selected all.
            editor.setSelectedRange(NSRange(location: 0, length: 0))
        }
        let range = editor.selectedRange()
        let sample = "中文测试"
        if editor.string.isEmpty && range == NSRange(location: 0, length: 0) { emit("empty") }
        else if editor.string == sample && range == NSRange(location: sample.utf16.count, length: 0) { emit("inserted") }
        else if editor.string == sample && range == NSRange(location: 0, length: sample.utf16.count) { emit("selected") }
        else if editor.string == sample && range == NSRange(location: 0, length: 0) { emit("moved") }
        else { emit("unexpected") }
    }
}
DispatchQueue.main.async {
    window.orderBack(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
        emit("ready \(getpid()) \(window.windowNumber)")
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 10) { exit(8) }
app.run()
