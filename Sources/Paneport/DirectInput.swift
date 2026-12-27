import AppKit
import ApplicationServices

/// Receives only bound normal Chrome windows from a live, opted-in paired controller.
/// Never activate Chrome, post to the global event stream, or borrow the clipboard.
@MainActor final class DirectInput {
    static var authorized: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }

    // A click must precede typing. In particular, possession of a peer credential
    // alone cannot direct a keystroke to whatever currently has the keyboard.
    private(set) var hoverCursor: String?
    private var clicked: RemoteWindow?
    private var front: NSRunningApplication?
    private var browser: NSRunningApplication?
    private var observed: NSObjectProtocol?

    func reset() {
        hoverCursor = nil
        clicked = nil
        front = nil
        browser = nil
        if let observed {
            NSWorkspace.shared.notificationCenter.removeObserver(observed)
            self.observed = nil
        }
    }

    deinit {
        if let observed { NSWorkspace.shared.notificationCenter.removeObserver(observed) }
    }

    private func deny(_ reason: String) -> String {
        reset()
        return reason
    }

    private func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    // AX does not supply a portable CGWindowID. A unique, exact frame in both
    // snapshots is required. Minimized windows and ambiguous geometry fail closed.
    private func focused(_ state: RemoteWindow) -> Bool {
        let app = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let value = attribute(app, kAXFocusedWindowAttribute as CFString),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        return matches(window, state)
    }

    private func matches(_ window: AXUIElement, _ state: RemoteWindow) -> Bool {
        guard attribute(window, kAXRoleAttribute as CFString) as? String == kAXWindowRole,
              attribute(window, kAXMinimizedAttribute as CFString) as? Bool == false else { return false }
        return frame(window) == state.box.rect
    }

    private func frame(_ window: AXUIElement) -> CGRect? {
        guard let p = attribute(window, kAXPositionAttribute as CFString),
              let s = attribute(window, kAXSizeAttribute as CFString),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func child(_ element: AXUIElement, _ name: CFString) -> AXUIElement? {
        guard let item = attribute(element, name), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }

    // This is a read-only hit test. Never ask the system-wide AX object,
    // click to elicit focus, read a field value, or move the desktop pointer.
    private func cursor(at point: CGPoint, in state: RemoteWindow) -> String {
        let application = AXUIElementCreateApplication(state.pid)
        let deadline = ContinuousClock.now + .milliseconds(24)
        AXUIElementSetMessagingTimeout(application, 0.015)
        // Query the application role first so that a lazy AX tree can initialize.
        guard attribute(application, kAXRoleAttribute as CFString) as? String == kAXApplicationRole else { return "arrow" }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit) == .success,
              var node = hit else { return "arrow" }
        var pid: pid_t = 0
        AXUIElementSetMessagingTimeout(node, 0.01)
        guard AXUIElementGetPid(node, &pid) == .success, pid == state.pid,
              let window = child(node, kAXWindowAttribute as CFString) else { return "arrow" }
        AXUIElementSetMessagingTimeout(window, 0.01)
        guard matches(window, state) else { return "arrow" }
        // Static labels and images can be children of a link or button.
        for _ in 0..<5 {
            guard ContinuousClock.now < deadline, !CFEqual(node, window) else { break }
            AXUIElementSetMessagingTimeout(node, 0.01)
            guard let role = attribute(node, kAXRoleAttribute as CFString) as? String else { break }
            switch role {
            case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField": return "text"
            case "AXLink", "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton": return "hand"
            case "AXStaticText", "AXImage", "AXGroup": break
            default: return "arrow"
            }
            guard let parent = child(node, kAXParentAttribute as CFString) else { break }
            node = parent
        }
        return "arrow"
    }

    // Chrome's native focus command can activate a background browser. Find the
    // real toolbar field in the verified window instead. Do not traverse web content.
    private func addressPoint(_ state: RemoteWindow) -> CGPoint? {
        let app = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let window = child(app, kAXFocusedWindowAttribute as CFString) else { return nil }
        var remaining = 128, matches = [CGPoint]()
        func visit(_ node: AXUIElement, _ depth: Int, _ toolbar: Bool) {
            guard remaining > 0, depth <= 12 else { return }
            remaining -= 1
            guard let role = attribute(node, kAXRoleAttribute as CFString) as? String else { return }
            if role == kAXTextFieldRole, toolbar {
                guard let p = attribute(node,kAXPositionAttribute as CFString),
                      let s = attribute(node,kAXSizeAttribute as CFString),
                      CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return }
                var origin = CGPoint.zero, size = CGSize.zero
                guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
                      AXValueGetValue(s as! AXValue, .cgSize, &size) else { return }
                let field = CGRect(origin: origin, size: size)
                guard state.box.rect.contains(field), field.width >= 80, field.height >= 10 else { return }
                matches.append(CGPoint(x: field.midX - state.box.rect.minX, y: field.midY - state.box.rect.minY))
                return
            }
            guard [kAXWindowRole, kAXGroupRole, kAXToolbarRole, kAXSplitGroupRole, kAXComboBoxRole].contains(role),
                  let nodes = attribute(node, kAXChildrenAttribute as CFString) as? [AXUIElement] else { return }
            for node in nodes { visit(node, depth + 1, toolbar || role == kAXToolbarRole) }
        }
        visit(window, 0, false)
        return remaining > 0 && matches.count == 1 ? matches[0] : nil
    }

    private func visibleIdentity(_ state: RemoteWindow) -> Bool {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] else { return false }
        var numbers = [UInt32]()
        for row in rows where row["kCGWindowOwnerPID"] as? Int32 == state.pid {
            guard let layer = row["kCGWindowLayer"] as? Int,
                  let bounds = row["kCGWindowBounds"] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  let number = row["kCGWindowNumber"] as? UInt32 else { return false }
            if layer == 0 && rect == state.box.rect { numbers.append(number) }
            if (101...104).contains(layer), rect.intersects(state.box.rect) { return false }
        }
        return numbers == [state.number]
    }

    private func flags(_ bits: Int) -> NSEvent.ModifierFlags {
        var value: NSEvent.ModifierFlags = []
        if bits & 1 != 0 { value.insert(.shift) }
        if bits & 2 != 0 { value.insert(.control) }
        if bits & 4 != 0 { value.insert(.option) }
        if bits & 8 != 0 { value.insert(.command) }
        return value
    }

    private func click(_ state: RemoteWindow, x: Int, y: Int, button: Int, count: Int, mods: Int) -> [CGEvent]? {
        guard let height = NSScreen.screens.first?.frame.height else { return nil }
        // A foreign numbered NSEvent is converted in the sender's screen space.
        // The receiving AppKit decodes its CG coordinates as window-relative.
        let point = CGPoint(x: CGFloat(x), y: height - CGFloat(y))
        let right = button == 1
        let result = [true, false].compactMap { down -> CGEvent? in
            let type: NSEvent.EventType = right ? (down ? .rightMouseDown : .rightMouseUp)
                                                 : (down ? .leftMouseDown : .leftMouseUp)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags(mods),
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(state.number),
                context: nil, eventNumber: 1, clickCount: count, pressure: down ? 1 : 0)?.cgEvent
        }
        return result.count == 2 ? result : nil
    }

    private func key(_ state: RemoteWindow, code: Int, mods: Int, text: String? = nil) -> [CGEvent]? {
        guard let virtual = UInt16(exactly: code) else { return nil }
        let modifiers = flags(mods)
        let literal: String
        if let text { literal = text }
        else {
            guard let sym = RemoteKeys.symbols[virtual] else { return nil }
            let special: [UInt16: String] = [
                36:"\r", 48:"\t", 51:"\u{7f}", 53:"\u{1b}", 76:"\u{3}",
                123:"\u{f702}",124:"\u{f703}",125:"\u{f701}",126:"\u{f700}",
                115:"\u{f729}",116:"\u{f72c}",117:"\u{f728}",119:"\u{f72b}",121:"\u{f72d}"]
            if let key = special[virtual] { literal = key }
            else if sym < 128, let scalar = UnicodeScalar(sym) { literal = String(scalar) }
            else { return nil }
        }
        let result = [true, false].compactMap { down -> CGEvent? in
            let event = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero,
                modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: Int(state.number), context: nil, characters: literal,
                charactersIgnoringModifiers: literal, isARepeat: false, keyCode: virtual)?.cgEvent
            if let text {
                let chars = Array(text.utf16)
                event?.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
            }
            return event
        }
        return result.count == 2 ? result : nil
    }

    func send(_ request: HostInputRequest, to state: RemoteWindow) -> String? {
        hoverCursor = nil
        func reject(_ reason: String) -> String {
            if case .hover = request.action { return reason }
            return deny(reason)
        }
        guard state.id == request.id, state.box == request.box, state.box.valid,
              state.number == request.number, state.pid > 1, state.number > 0 else { return reject("stale") }
        guard Self.authorized, let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              let active = NSWorkspace.shared.frontmostApplication,
              active.bundleIdentifier != "com.apple.loginwindow" else { return reject("unavailable") }
        guard let app = NSRunningApplication(processIdentifier: state.pid),
              !app.isTerminated, !app.isHidden, app.bundleIdentifier == "com.google.Chrome",
              visibleIdentity(state) else { return reject("stale") }
        guard state.popups?.isEmpty == true else { return reject("blocked") }

        func stillBound() -> Bool {
            !app.isTerminated && NSWorkspace.shared.frontmostApplication == active && visibleIdentity(state)
        }
        func typePair(_ events: [CGEvent]?) -> String? {
            guard let events else { return deny("unsupported") }
            guard let clicked, clicked.pid == state.pid, clicked.number == state.number,
                  clicked.id == state.id, clicked.box == state.box, front == active, browser == app,
                  stillBound(), focused(state), !app.isTerminated,
                  NSWorkspace.shared.frontmostApplication == active else { return deny("focus") }
            for event in events { event.postToPid(state.pid) }
            return nil
        }
        switch request.action {
        case let .hover(x, y):
            guard (0..<state.box.width).contains(x), (0..<state.box.height).contains(y) else { return "stale" }
            let point = CGPoint(x: state.box.x + x, y: state.box.y + y)
            let shape = cursor(at: point, in: state)
            guard stillBound() else { return "stale" }
            hoverCursor = shape
            return nil
        case let .click(x, y, button, count, mods):
            reset()
            guard button == 0, mods & 14 == 0 else { return deny("unsupported") }
            if active == app && !focused(state) { return deny("focus") }
            guard let events = click(state, x:x, y:y, button:button, count:count, mods:mods),
                  stillBound() else { return deny("stale") }
            for event in events { event.postToPid(state.pid) }
            clicked = state
            front = active
            browser = app
            observed = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.reset() } }
            return nil
        case .scroll:
            // CGEvent scrolling has no public window-number constructor.
            return deny("unsupported")
        case let .key(code, mods):
            if mods == 8, code == 37 { // Command-L
                guard focused(state), let p = addressPoint(state) else { return deny("unsupported") }
                return typePair(click(state, x:Int(p.x), y:Int(p.y), button:0, count:1, mods:0))
            }
            if mods == 8, code == 0 { // Command-A in the current editor
                let ax = AXUIElementCreateApplication(state.pid)
                AXUIElementSetMessagingTimeout(ax, 0.08)
                let field = child(ax, kAXFocusedUIElementAttribute as CFString)
                let single = field.flatMap { attribute($0,kAXRoleAttribute as CFString) as? String } == kAXTextFieldRole
                if let error = typePair(key(state, code:single ? 123 : 126, mods:8)) { return error }
                return typePair(key(state, code:single ? 124 : 125, mods:9))
            }
            // App/menu shortcuts can activate a window or operate outside the selection.
            guard (mods & 14 == 0) || ((123...126).contains(code) && [4,5,8,9].contains(mods))
                else { return deny("unsupported") }
            return typePair(key(state, code:code, mods:mods))
        case let .text(text):
            // Chrome discards multi-character NSEvent commits when in the background.
            // Confirm the recipient before each pair. Do not retry a partial commit.
            guard !text.isEmpty, text.utf16.count <= 64, text.unicodeScalars.allSatisfy({ $0.value <= 0xffff })
                else { return deny("unsupported") }
            let deadline = ContinuousClock.now + .milliseconds(400)
            for scalar in text.unicodeScalars {
                guard ContinuousClock.now < deadline else { return deny("stale") }
                if let error = typePair(key(state, code:0, mods:0, text:String(scalar))) { return error }
            }
            return nil
        }
    }
}
