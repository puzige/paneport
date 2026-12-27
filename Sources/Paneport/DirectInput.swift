import AppKit
import ApplicationServices

/// Receives only selected windows from a live, opted-in paired controller.
/// Never activate an app, post to the desktop event stream, or borrow the clipboard.
@MainActor final class DirectInput {
    static var authorized: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }

    // A click must precede typing. In particular, possession of a peer credential
    // alone cannot direct a keystroke to whatever currently has the keyboard.
    private(set) var hoverCursor: String?
    private var clicked: RemoteWindow?
    private var expectedSelection: Selection?
    private var editor: AXUIElement?
    private var front: NSRunningApplication?
    private var browser: NSRunningApplication?
    private var observed: NSObjectProtocol?
    // A caller that already identified an editable control can narrow this
    // sink to that control. Never accept a different field at the same point.
    private let editorConstraint: ((AXUIElement) -> Bool)?

    init(editorConstraint: ((AXUIElement) -> Bool)? = nil) {
        self.editorConstraint = editorConstraint
    }

    func reset() {
        hoverCursor = nil
        clicked = nil
        expectedSelection = nil
        editor = nil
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

    // Non-browser input requires an exact AX window ID, including when
    // several WindowServer surfaces occupy the same rectangle.
    private func focused(_ state: RemoteWindow) -> Bool {
        let app = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let value = attribute(app, kAXFocusedWindowAttribute as CFString),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        return matches(window, state)
    }

    private func eligibleRole(_ window: AXUIElement) -> Bool {
        let role = attribute(window, kAXSubroleAttribute as CFString) as? String
#if PANEPORT_WINDOW_TRIAL
        // Only the local, marker-bound diagnostic may probe an explicitly
        // identified nonmodal dialog. Peers cannot request this capability.
        if editorConstraint != nil && role == kAXDialogSubrole {
            return attribute(window,kAXModalAttribute as CFString) as? Bool == false
        }
#endif
        return role == kAXStandardWindowSubrole
    }

    private func matches(_ window: AXUIElement, _ state: RemoteWindow) -> Bool {
        if state.nativeInput == true {
#if HYBRID_TRIAL
            return false
#else
            var pid: pid_t = 0
            guard AXUIElementGetPid(window, &pid) == .success, pid == state.pid,
                  WindowInventory.number(of: window) == state.number,
                  eligibleRole(window),
                  attribute(window, kAXModalAttribute as CFString) as? Bool != true,
                  attribute(window, "AXFullScreen" as CFString) as? Bool != true,
                  (attribute(window, "AXSheets" as CFString) as? [AXUIElement] ?? []).isEmpty
            else { return false }
#endif
        }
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
        return state.nativeInput == true ? numbers.contains(state.number) : numbers == [state.number]
    }

    private func nativeBinding(_ state: RemoteWindow, app: NSRunningApplication) -> Bool {
#if HYBRID_TRIAL
        return false
#else
        guard let bundle = app.bundleIdentifier, bundle == state.bundleID, NativeWindows.supports(bundle),
              app.activationPolicy == .regular, !app.isHidden, !app.isTerminated,
              let token = WindowInventory.instance(pid: state.pid), token == state.instance else { return false }
        let process = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(process, 0.06)
        guard let windows = attribute(process, kAXWindowsAttribute as CFString) as? [AXUIElement],
              windows.count <= 128 else { return false }
        var target: AXUIElement?
        for window in windows {
            AXUIElementSetMessagingTimeout(window, 0.04)
            if WindowInventory.number(of: window) == state.number {
                guard target == nil else { return false }
                target = window
            }
        }
        guard let target, matches(target, state) else { return false }
        var current: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(process, kAXFocusedWindowAttribute as CFString, &current)
        // A fully inactive app may have no key window. Only addressed AX
        // edits and numbered scrolling can use this path. A timeout is not
        // evidence of absence. Raw keyboard delivery always requires focus.
        if result == .noValue {
            return !app.isActive && windows.allSatisfy {
                attribute($0, kAXSubroleAttribute as CFString) as? String == kAXStandardWindowSubrole &&
                    attribute($0, kAXModalAttribute as CFString) as? Bool != true
            }
        }
        guard result == .success, let current, CFGetTypeID(current) == AXUIElementGetTypeID() else { return false }
        let focused = current as! AXUIElement
        guard eligibleRole(focused),
              attribute(focused, kAXModalAttribute as CFString) as? Bool != true else { return false }
        if editorConstraint != nil { return CFEqual(focused,target) }
        return !app.isActive || CFEqual(focused, target)
#endif
    }

    // GPUI can expose the window, but no native editing element. Do not
    // generalize PID keyboard routing to other apps or multi-window processes.
    private func singleCanvas(_ state: RemoteWindow) -> Bool {
        guard state.nativeInput == true, state.bundleID == "dev.zed.Zed" else { return false }
        let process = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(process, 0.04)
        guard let field = child(process, kAXFocusedUIElementAttribute as CFString),
              attribute(field, kAXRoleAttribute as CFString) as? String == kAXWindowRole,
              let windows = attribute(process, kAXWindowsAttribute as CFString) as? [AXUIElement],
              windows.count == 1, CFEqual(windows[0], field), matches(field, state), focused(state),
              let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] else { return false }
        let surfaces = all.filter { $0["kCGWindowOwnerPID"] as? Int32 == state.pid }
        return surfaces.count == 1 && surfaces.first?["kCGWindowNumber"] as? UInt32 == state.number
    }

    // An ordinary AppKit view can activate its application on mouse down.
    // Use the exact text element and range, without simulating a click or
    // changing AXFocused, and never replace an entire field via AXValue.
    private struct Selection: Equatable {
        let start, length, count: Int
    }

    private func rangeValue(_ value: CFTypeRef?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return range
    }

    private func selection(_ field: AXUIElement) -> Selection? {
        guard let n = attribute(field, kAXNumberOfCharactersAttribute as CFString) as? Int,
              let r = rangeValue(attribute(field, kAXSelectedTextRangeAttribute as CFString)),
              n >= r.location, r.length <= n - r.location else { return nil }
        return Selection(start: r.location, length: r.length, count: n)
    }

    private func writable(_ field: AXUIElement, _ key: String) -> Bool {
        var yes = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(field, key as CFString, &yes) == .success && yes.boolValue
    }

    private func ownsEditor(_ field: AXUIElement, _ state: RemoteWindow) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success, pid == state.pid,
              let owner = child(field, kAXWindowAttribute as CFString), matches(owner, state),
              let role = attribute(field, kAXRoleAttribute as CFString) as? String,
              ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role),
              attribute(field, kAXSubroleAttribute as CFString) as? String != "AXSecureTextField",
              attribute(field, "AXProtectedContent" as CFString) as? Bool != true,
              attribute(field, kAXEnabledAttribute as CFString) as? Bool != false,
              writable(field, kAXSelectedTextRangeAttribute), writable(field, kAXSelectedTextAttribute),
              editorConstraint?(field) ?? true
        else { return false }
        return true
    }

    private func select(_ field: AXUIElement, _ next: Selection) -> Bool {
        var span = CFRange(location: next.start, length: next.length)
        guard let data = AXValueCreate(.cfRange, &span),
              AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, data) == .success,
              selection(field) == next else { return false }
        expectedSelection = next
        return true
    }

    private func placeCaret(_ state: RemoteWindow, at point: CGPoint, verify: () -> Bool, stillLive: () -> Bool) -> Bool {
        let app = AXUIElementCreateApplication(state.pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let field = hit else { return false }
        AXUIElementSetMessagingTimeout(field, 0.04)
        guard ownsEditor(field, state), let bounds = frame(field), bounds.contains(point),
              let before = selection(field) else { return false }
        var position = point
        var result: CFTypeRef?
        guard let param = AXValueCreate(.cgPoint, &position),
              AXUIElementCopyParameterizedAttributeValue(field, kAXRangeForPositionParameterizedAttribute as CFString,
                                                         param, &result) == .success,
              let r = rangeValue(result), r.location <= before.count, verify(), ownsEditor(field, state),
              frame(field) == bounds, selection(field) == before, stillLive(),
              select(field, Selection(start: r.location, length: 0, count: before.count)) else { return false }
        editor = field
        return true
    }

    private func edit(_ state: RemoteWindow, _ action: HostInputRequest.Action,
                      verify: () -> Bool, stillLive: () -> Bool) -> String? {
        guard let field = editor, let before = expectedSelection else { return deny("focus") }
        // Binding can take several AX calls. Check the editor and range after
        // that work, immediately before changing the selection or its text.
        func ready() -> Bool {
            verify() && ownsEditor(field, state) && selection(field) == before && stillLive()
        }
        let replacement: String
        switch action {
        case .key(code: 0, mods: 8): // Select all within this control only.
            guard ready(), select(field, Selection(start: 0, length: before.count, count: before.count))
            else { return deny("focus") }
            return nil
        case .key(code: 51, mods: 0) where before.length > 0: replacement = ""
        case .text(let text) where !text.isEmpty && text.utf16.count <= 64: replacement = text
        default: return deny("unsupported")
        }
        let added = replacement.utf16.count
        guard before.count <= Int.max - added, ready(),
              AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, replacement as CFString) == .success
        else { return deny("focus") }
        let next = Selection(start: before.start + added, length: 0, count: before.count - before.length + added)
        guard selection(field) == next else { return deny("focus") }
        expectedSelection = next
        return nil
    }

    // Start with a window-numbered event so AppKit retains the target window
    // and local point. A wheel created from a global point alone is ambiguous.
    private func wheel(_ state: RemoteWindow, x: Int, y: Int, dx: Int, dy: Int) -> CGEvent? {
        guard let height = NSScreen.screens.first?.frame.height,
              let event = NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: CGFloat(x), y: height - CGFloat(y)),
                  modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(state.number),
                  context: nil, eventNumber: 1, clickCount: 0, pressure: 0)?.cgEvent,
              let template = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                    wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return nil }
        event.type = .scrollWheel
        for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1,
            .scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
            .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2] {
            event.setIntegerValueField(field, value: template.getIntegerValueField(field))
        }
        guard let decoded = NSEvent(cgEvent: event), decoded.type == .scrollWheel,
              decoded.windowNumber == Int(state.number), event.location == CGPoint(x: x, y: y),
              decoded.scrollingDeltaX == CGFloat(dx), decoded.scrollingDeltaY == CGFloat(dy) else { return nil }
        return event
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
        let native = state.nativeInput == true
        if editorConstraint != nil {
            guard native else { return reject("unsupported") }
            switch request.action {
            case .click: break
            case .text, .key: guard editor != nil else { return deny("focus") }
            default: return reject("unsupported")
            }
        }
        let deadline = request.deadline ?? (ProcessInfo.processInfo.systemUptime + 0.6)
        guard state.id == request.id, state.box == request.box, state.validForDisplay, state.viewOnly != true,
              state.number == request.number, state.pid > 1, state.number > 0 else { return reject("stale") }
        guard Self.authorized, let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              let active = NSWorkspace.shared.frontmostApplication,
              active.bundleIdentifier != "com.apple.loginwindow" else { return reject("unavailable") }
        guard let app = NSRunningApplication(processIdentifier: state.pid),
              !app.isTerminated, !app.isHidden,
              native ? nativeBinding(state, app: app) : app.bundleIdentifier == "com.google.Chrome",
              visibleIdentity(state) else { return reject("stale") }
        guard state.popups?.isEmpty == true else { return reject("blocked") }

        func live() -> Bool {
            guard !app.isTerminated, !app.isHidden, NSWorkspace.shared.frontmostApplication == active,
                  let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                  session["CGSSessionScreenIsLocked"] as? Bool != true, Self.authorized,
                  !native || ProcessInfo.processInfo.systemUptime < deadline else { return false }
            return true
        }
        func stillBound() -> Bool {
            live() && (!native || nativeBinding(state, app: app)) && visibleIdentity(state) && live()
        }
        func sameClick() -> Bool {
            guard let clicked else { return false }
            return clicked.pid == state.pid && clicked.number == state.number &&
                clicked.id == state.id && clicked.box == state.box && front == active && browser == app &&
                clicked.instance == state.instance && clicked.nativeInput == state.nativeInput
        }
        func typePair(_ events: [CGEvent]?) -> String? {
            guard let events else { return deny("unsupported") }
            guard sameClick(), stillBound(), focused(state), !native || singleCanvas(state), live()
            else { return deny("focus") }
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
            if native && (editorConstraint != nil || !singleCanvas(state)) {
                let point = CGPoint(x: state.box.x + x, y: state.box.y + y)
                guard mods == 0, count == 1, placeCaret(state, at: point, verify: stillBound, stillLive: live), live()
                else { return deny("unsupported") }
            } else {
                guard let events = click(state, x:x, y:y, button:button, count:count, mods:mods),
                      !native || events.allSatisfy({ NSEvent(cgEvent: $0)?.windowNumber == Int(state.number) &&
                          $0.location == CGPoint(x: x, y: y) }),
                      stillBound(), !native || singleCanvas(state), live() else { return deny("stale") }
                for event in events { event.postToPid(state.pid) }
            }
            clicked = state
            front = active
            browser = app
            observed = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.reset() } }
            return nil
        case let .scroll(x, y, dx, dy):
            guard native, let event = wheel(state, x: x, y: y, dx: dx, dy: dy) else { return deny("unsupported") }
            guard stillBound() else { return deny("stale") }
            event.postToPid(state.pid)
            return nil
        case .key where native && editor != nil, .text where native && editor != nil:
            guard sameClick() else { return deny("focus") }
            return edit(state, request.action, verify: stillBound, stillLive: live)
        case let .key(code, mods):
            if mods == 8, code == 37 { // Command-L
                guard !native, focused(state), let p = addressPoint(state) else { return deny("unsupported") }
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
