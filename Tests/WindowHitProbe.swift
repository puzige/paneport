// Optional macOS desktop regression. Uses only the test's own windows.
// swiftc -parse-as-library Tests/WindowHitProbe.swift -o .build/hit-test && .build/hit-test
import AppKit

@main @MainActor struct WindowHitProbe {
    enum Failure: Error { case noDisplay, noSpace, unexpectedHit, unexpectedOrder, childFailed }

    static func window(_ rect: NSRect, level: Int, passive: Bool) -> NSWindow {
        let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        w.hasShadow = false
        w.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.45)
        w.ignoresMouseEvents = passive
        w.level = .init(rawValue: level)
        w.orderFrontRegardless()
        return w
    }

    // Same bounds and stacking order for all three queries. No event is posted.
    static func check(_ box: NSRect, root: Int, observing: NSWindow? = nil) throws {
        let panel = window(box.insetBy(dx: 18, dy: 8), level: 103, passive: true)
        defer { panel.orderOut(nil) }
        let inside = NSPoint(x: box.midX, y: box.midY)
        let outside = NSPoint(x: box.minX + 8, y: box.midY)
        for passive in [true, false, true] {
            panel.ignoresMouseEvents = passive
            RunLoop.main.run(until: Date().addingTimeInterval(0.045))
            if let observing, observing.orderedIndex <= panel.orderedIndex {
                throw Failure.unexpectedOrder
            }
            guard NSWindow.windowNumber(at: inside, belowWindowWithWindowNumber: 0) ==
                    (passive ? root : panel.windowNumber),
                  NSWindow.windowNumber(at: outside, belowWindowWithWindowNumber: 0) == root
            else { throw Failure.unexpectedHit }
        }
    }

    static func main() {
        do { try run() } catch {
            print("Hit test failed", error)
            exit(1)
        }
    }

    static func run() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let args = CommandLine.arguments
        if args.count == 3, let root = Int(args[1]) {
            try check(NSRectFromString(args[2]), root: root)
            return
        }
        guard let area = NSScreen.screens.first?.visibleFrame else { throw Failure.noDisplay }
        let options = [area.minX + 18, area.maxX - 76].map {
            NSRect(x: $0, y: area.maxY - 60, width: 58, height: 38)
        }
        guard let box = options.first(where: {
            !$0.insetBy(dx: -100, dy: -100).contains(NSEvent.mouseLocation)
        }) else { throw Failure.noSpace }
        let root = window(box, level: 9, passive: false)
        defer { root.orderOut(nil) }
        try check(box, root: root.windowNumber, observing: root)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: args[0])
        child.arguments = [String(root.windowNumber), NSStringFromRect(box)]
        try child.run()
        child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw Failure.childFailed }
        print("Passed local and cross-process mouse-down hit tests with passive and active panels")
    }
}
