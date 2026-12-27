import AppKit
import ApplicationServices
import os

/// One instance per control pipe, confined to the serial relay worker. The
/// browser controller remains the sole authority for normal Chrome windows.
final class NativeWindows {
    typealias Object = [String: Any]
    enum Failure: Error { case changed, invalid }

    // The relay can be partway through selection or EOF cleanup when the
    // host changes mode. Serialize one AX write at a time with that change.
    // A quick on/off must never revive a worker's old foreground permission.
    struct ForegroundGrant {
        private static let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
        private let issued = generation.withLock { $0 }

        static func invalidate() { generation.withLock { $0 &+= 1 } }

        func perform(_ write: () -> AXError) throws {
            try Self.generation.withLockUnchecked { current in
                guard current == issued, !UserDefaults.standard.bool(forKey: "nativeInputEnabled"),
                      write() == .success else { throw Failure.changed }
            }
        }
    }

    // Discovery is based on live ordinary windows, never a saved list of
    // applications. Keep the dedicated Chrome path and sensitive system UI
    // out of generic AX enumeration.
    static func supports(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        guard !id.isEmpty, id.utf8.count <= 255, !id.contains("\\"), !id.contains("/"),
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.whitespacesAndNewlines).contains($0) })
        else { return false }
        let excluded = ["io.paneport", "com.google.chrome", "com.apple.systempreferences",
                        "com.apple.systemsettings", "com.apple.loginwindow", "com.apple.securityagent",
                        "com.apple.securityuicore", "com.apple.screensharing",
                        "com.agilebits", "com.bitwarden", "com.lastpass", "com.dashlane",
                        "com.keepersecurity", "com.1password", "com.apple.passbook"]
        return !excluded.contains(where: { id == $0 || id.hasPrefix($0 + ".") }) &&
            !["password","keychain","authenticator"].contains(where: id.contains)
    }

    static func identifier(_ pid: Int32, _ number: UInt32) -> String { "w\(pid)-\(number)" }

    struct Surface {
        let pid: Int32
        let number: UInt32
        let layer: Int
        let frame: CGRect
    }

    private static func stack() throws -> [Surface] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [Object] else { throw Failure.changed }
        return try info.compactMap { row in
            guard let layer = row["kCGWindowLayer"] as? Int,
                  let alpha = row["kCGWindowAlpha"] as? Double else { throw Failure.changed }
            guard layer >= 0, alpha > 0 else { return nil }
            guard let pid = row["kCGWindowOwnerPID"] as? Int32,
                  let number = row["kCGWindowNumber"] as? UInt32,
                  let box = row["kCGWindowBounds"] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: box) else { throw Failure.changed }
            if frame.isEmpty { return nil }
            // Ignore only the same full-screen system backing planes as Chrome.js.
            if frame == PopupLayout.screen, layer == 20 || layer == 2147483628,
               let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
               (layer == 20 ? id == "com.apple.dock" : id.hasPrefix("com.apple.")) { return nil }
            return Surface(pid: pid, number: number, layer: layer, frame: frame)
        }
    }

    static func unique(_ rows: [Surface], pid: Int32, frame: CGRect) -> Surface? {
        let matches = rows.filter { $0.pid == pid && $0.layer == 0 && $0.frame == frame }
        return matches.count == 1 ? matches.first : nil
    }

    // Same-PID panels alone are not enough. Only AX menu frames proven
    // below to descend from the selected window can be paired with a CG row.
    static func menus(_ rows: [Surface], target: Surface, verified: [CGRect]) -> [Surface] {
        guard !verified.isEmpty, let index = rows.firstIndex(where: { $0.number == target.number }) else {
            return []
        }
        let candidates = rows[..<index].filter {
            $0.pid == target.pid && (101...104).contains($0.layer) && $0.number > 0
                && verified.contains($0.frame) && $0.frame.intersects(target.frame)
                && $0.frame.intersects(PopupLayout.screen) && $0.frame.width <= 1920 && $0.frame.height <= 1080
        }
        return Array(candidates.filter { item in
            candidates.filter { $0.frame == item.frame }.count == 1
        }.prefix(4))
    }

    // Sequoia presents the compact Pinyin candidate strip in the typing
    // process, level 200. Do not grant arbitrary windows on that level.
    // Bind one strip to the lower edge of a focused, single-line AX field.
    static func candidateStrip(_ rows: [Surface], target: Surface, field: CGRect) -> Surface? {
        guard let index = rows.firstIndex(where: { $0.number == target.number }),
              target.frame.contains(field), field.width >= 24, (14...60).contains(field.height)
        else { return nil }
        let possible = rows[..<index].filter { $0.pid == target.pid && $0.layer == 200 }
        guard possible.count == 1, let strip = possible.first,
              strip.number > 0, strip.frame.height == 28, (64...900).contains(strip.frame.width),
              abs(strip.frame.minY - field.maxY) <= 10,
              (field.minX - 16 ... field.maxX).contains(strip.frame.minX),
              strip.frame.intersects(target.frame), PopupLayout.screen.contains(strip.frame)
        else { return nil }
        return strip
    }

    // On Sequoia, sharing a window adds an AppKit child over the title-bar
    // controls. This never grants pointer, preview or media access to the child.
    // Require AX to confirm that the actual first responder still belongs to
    // the selected window. A second panel or ambiguous geometry blocks typing.
    static func keyboardClear(_ rows: [Surface], target: Surface, menus: [Surface],
                              ownsResponder: () -> Bool) -> Bool {
        guard let index = rows.firstIndex(where: { $0.number == target.number }) else { return false }
        let other = rows[..<index].filter { row in
            row.pid == target.pid && !menus.contains(where: { $0.number == row.number })
                && row.frame.intersects(target.frame)
        }
        if other.isEmpty { return true }
        guard other.count == 1, let child = other.first, child.layer == 0, child.number > 0,
              child.frame == CGRect(x: target.frame.minX + 8, y: target.frame.minY + 4,
                                    width: 52, height: 20) else { return false }
        return ownsResponder()
    }

    // Preserve the parent outside obstructions. Unknown panels remain vetoes.
    static func obstruction(_ rows: [Surface], target: Surface, menus: [Surface] = []) throws -> [CGRect] {
        guard let index = rows.firstIndex(where: { $0.number == target.number }),
              rows[index].pid == target.pid, rows[index].frame == target.frame,
              rows[index].layer == 0 else { throw Failure.changed }
        let surfaces = ([target] + menus).map { $0.frame.intersection(PopupLayout.screen) }
        var blocked = [CGRect]()
        for row in rows[..<index] where !menus.contains(where: { $0.number == row.number }) {
            for frame in surfaces {
                let clip = frame.intersection(row.frame.integral)
                if !clip.isEmpty, !blocked.contains(clip) {
                    blocked.append(clip)
                    if blocked.count > 32 { return surfaces }
                }
            }
        }
        return blocked
    }

    // Each x strip has constant coverage. A combination of several overlays
    // may hide the entire target even if none of them encloses it.
    static func visible(_ parent: CGRect, blocked: [CGRect]) -> Bool {
        guard !blocked.isEmpty else { return true }
        let cuts = Set([parent.minX] + blocked.map(\.maxX))
        for x in cuts where x >= parent.minX && x < parent.maxX {
            let column = blocked.filter { $0.minX <= x && $0.maxX > x }.sorted { $0.minY < $1.minY }
            var y = parent.minY
            for rect in column {
                if rect.minY > y { break }
                y = max(y, rect.maxY)
            }
            if y < parent.maxY { return true }
        }
        return false
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ window: AXUIElement) -> CGRect? {
        guard let p = attribute(window, kAXPositionAttribute),
              let s = attribute(window, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        let value = CGRect(origin: point, size: size)
        guard !value.isEmpty, value == value.integral, value.width <= 16384,
              value.height <= 16384 else { return nil }
        return value
    }

    private static func excluded(_ element: AXUIElement) -> Bool {
        if let role = attribute(element, kAXRoleAttribute) as? String, role != kAXWindowRole { return true }
        if let subrole = attribute(element, kAXSubroleAttribute) as? String,
           [kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole].contains(subrole) { return true }
        return attribute(element, kAXMinimizedAttribute) as? Bool == true ||
            attribute(element, "AXFullScreen") as? Bool == true ||
            attribute(element, kAXModalAttribute) as? Bool == true
    }

    private static func normal(_ element: AXUIElement) -> Bool {
        guard attribute(element, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(element, kAXMinimizedAttribute) as? Bool == false,
              attribute(element, "AXFullScreen") as? Bool != true,
              attribute(element, kAXModalAttribute) as? Bool != true else { return false }
        for key in [kAXPositionAttribute, kAXSizeAttribute] {
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, key as CFString, &writable) == .success,
                  writable.boolValue else { return false }
        }
        return true
    }

    private final class Window {
        let app: NSRunningApplication
        let bundle: String
        let process: AXUIElement
        let element: AXUIElement
        let number: UInt32
        let original: CGRect
        let exact: Bool
        var foreground: ForegroundGrant?
        var applied: CGRect?
        var pid: Int32 { app.processIdentifier }
        var id: String { identifier(pid, number) }

        init(_ app: NSRunningApplication, bundle: String, process: AXUIElement, element: AXUIElement,
             number: UInt32, original: CGRect, exact: Bool) {
            self.exact = exact
            self.app = app
            self.bundle = bundle
            self.process = process
            self.element = element
            self.number = number
            self.original = original
        }

        func resolve(_ rows: [Surface]) throws -> Surface {
            guard !app.isTerminated, app.bundleIdentifier == bundle, supports(bundle), AXIsProcessTrusted(),
                  normal(element), let rect = frame(element),
                  let match = rows.first(where: { $0.number == number && $0.pid == pid && $0.layer == 0 }),
                  match.frame == rect else { throw Failure.changed }
            if let live = WindowInventory.number(of: element) {
                guard live == number else { throw Failure.changed }
            } else {
                // Never downgrade an exact binding. On older systems recheck
                // both sides before allowing even a restore at the old bounds.
                guard !exact, unique(rows, pid: pid, frame: rect)?.number == number,
                      let siblings = attribute(process, kAXWindowsAttribute) as? [AXUIElement] else {
                    throw Failure.changed
                }
                let hits = siblings.filter { frame($0) == rect }
                guard hits.count == 1, let hit = hits.first, CFEqual(hit, element) else { throw Failure.changed }
            }
            return match
        }

        // The AX setter may return before WindowServer publishes the new
        // frame. Only re-read the original binding, never repeat a mutation.
        private func settle() throws {
            for attempt in 0..<9 {
                if let current = try? resolve(stack()), current.frame == applied { return }
                if attempt < 8 { Thread.sleep(forTimeInterval: 0.018) }
            }
            throw Failure.changed
        }

        func focus() throws {
            guard let foreground else { throw Failure.changed }
            _ = try resolve(stack())
            if focused { return }
            if !frontmost {
                try foreground.perform {
                    AXUIElementSetAttributeValue(process, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                }
            }
            try foreground.perform { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
            for _ in 0..<8 {
                if focused { return }
                Thread.sleep(forTimeInterval: 0.025)
            }
            throw Failure.changed
        }

        // The relay runs off the main run loop. Read the live AX process
        // state rather than NSRunningApplication's cached activation flag.
        var frontmost: Bool {
            attribute(process, kAXFrontmostAttribute) as? Bool == true
        }

        var focused: Bool {
            guard frontmost, let front = attribute(process, kAXFocusedWindowAttribute),
                  CFGetTypeID(front) == AXUIElementGetTypeID() else { return false }
            return CFEqual(front, element)
        }

        // Restore only the same retained AX object at our last applied frame.
        func restore() {
            guard let applied, !app.isTerminated, AXIsProcessTrusted(),
                  let current = try? resolve(stack()), current.frame == applied else { return }
            // A mode change suppresses even the old foreground layout restore.
            guard (try? setFrame(original)) != nil else { return }
            try? settle()
        }

        private func setFrame(_ rect: CGRect) throws {
            var point = rect.origin, size = rect.size
            guard let foreground, let p = AXValueCreate(.cgPoint, &point), let s = AXValueCreate(.cgSize, &size) else {
                throw Failure.changed
            }
            defer { applied = frame(element) }
            guard let current = frame(element) else { throw Failure.changed }
            if current.size != size {
                try foreground.perform { AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, s) }
            }
            if frame(element)?.origin != point {
                try foreground.perform { AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p) }
            }
        }

        func resize(width: Int, height: Int, offset: Int) throws {
            let rows = try stack()
            let current = try resolve(rows)
            let w = min(1920, max(540, width)), h = min(944, max(340, height))
            // Do not create an ambiguous AX/CG binding, even temporarily,
            // when another window already occupies the intended position.
            for dy in 0..<8 {
                let rect = CGRect(x: (1920 - w) / 2, y: 38 + (944 - h) / 2 + offset + dy,
                                  width: w, height: h)
                if rows.contains(where: { $0.pid == pid && $0.layer == 0 && $0.number != number && $0.frame == rect }) {
                    continue
                }
                if rect != current.frame {
                    try setFrame(rect)
                    try settle()
                }
                return
            }
            throw Failure.changed
        }

        private func menuFrames(from start: CFTypeRef) -> [CGRect] {
            var node = start
            var frames = [CGRect]()
            for _ in 0..<10 {
                guard CFGetTypeID(node) == AXUIElementGetTypeID() else { break }
                if CFEqual(node, element) { return frames }
                let item = node as! AXUIElement
                AXUIElementSetMessagingTimeout(item, 0.03)
                guard let role = attribute(item, kAXRoleAttribute) as? String,
                      role != kAXWindowRole, role != kAXMenuBarRole else { break }
                if role == kAXMenuRole, let rect = frame(item) { frames.append(rect) }
                guard let parent = attribute(item, kAXParentAttribute) else { break }
                node = parent
            }
            return []
        }

        // AppKit often keeps AXFocusedUIElement on the field while a popup
        // is tracking. Hit-test only candidate menus of this process. Their
        // AX ancestors must still lead back to this exact selected window.
        private func menuFrames(_ rows: [Surface], target: Surface) -> [CGRect] {
            var verified = [CGRect]()
            if let focus = attribute(process, kAXFocusedUIElementAttribute) {
                verified = menuFrames(from: focus)
            }
            let candidates = rows.prefix(while: { $0.number != number }).filter {
                $0.pid == pid && (101...104).contains($0.layer) && $0.frame.intersects(target.frame)
            }
            for item in candidates.prefix(4) where !verified.contains(item.frame) {
                var child: AXUIElement?
                guard AXUIElementCopyElementAtPosition(process, Float(item.frame.midX), Float(item.frame.midY),
                                                       &child) == .success, let child else { continue }
                verified.append(contentsOf: menuFrames(from: child))
            }
            return verified
        }

        private func focusedField() -> CGRect? {
            guard let focus = attribute(process, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focus) == AXUIElementGetTypeID() else { return nil }
            let field = focus as! AXUIElement
            guard attribute(field, kAXRoleAttribute) as? String == kAXTextFieldRole,
                  attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  attribute(field, kAXFocusedAttribute) as? Bool == true,
                  let owner = attribute(field, kAXWindowAttribute), CFEqual(owner, element),
                  let range = attribute(field, kAXSelectedTextRangeAttribute),
                  CFGetTypeID(range) == AXValueGetTypeID(), focused else { return nil }
            return frame(field)
        }

        func state(_ rows: [Surface]) throws -> Object {
            let target = try resolve(rows)
            let active = focused
            let possible = active && rows.contains(where: { $0.pid == pid && (101...104).contains($0.layer) })
            var panels = possible ? menus(rows, target: target, verified: menuFrames(rows, target: target)) : []
            if active, !possible, rows.contains(where: { $0.pid == pid && $0.layer == 200 }),
               let field = focusedField(), let strip = candidateStrip(rows, target: target, field: field) {
                panels = [strip]
            }
            let blocked = try obstruction(rows, target: target, menus: panels)
            let clear = blocked.isEmpty && panels.isEmpty
            let popups: [Object] = panels.map { ["number":$0.number, "layer":$0.layer, "box":box($0.frame)] }
            let keyboard = active && keyboardClear(rows, target: target, menus: panels) {
                guard let focus = attribute(process, kAXFocusedUIElementAttribute),
                      CFGetTypeID(focus) == AXUIElementGetTypeID() else { return false }
                if CFEqual(focus, element) { return true }
                let responder = focus as! AXUIElement
                guard let owner = attribute(responder, kAXWindowAttribute), CFEqual(owner, element),
                      attribute(responder, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole
                else { return false }
                return true
            }
            return ["id": id, "pid": pid, "number": number, "box": box(target.frame),
                    "clear": clear, "focus": active && clear, "active": active,
                    "keyboard": keyboard && visible(target.frame, blocked: blocked),
                    "popups": popups, "blocked": blocked.map(box)]
        }
    }

    private static func box(_ rect: CGRect) -> [String: Int] {
        ["x": Int(rect.minX), "y": Int(rect.minY), "width": Int(rect.width), "height": Int(rect.height)]
    }

    private final class Entry {
        let app: NSRunningApplication
        let target: WindowInventory.Record
        let token: String
        let control: Window?
        var id: String { identifier(target.pid, target.number) }
        init(app: NSRunningApplication, target: WindowInventory.Record, token: String, control: Window?) {
            self.app = app
            self.target = target
            self.token = token
            self.control = control
        }

        var live: Bool {
            !app.isTerminated && !app.isHidden && app.bundleIdentifier == target.bundle &&
                WindowInventory.instance(pid: target.pid) == token
        }

        func resolve(_ rows: [Surface]) throws -> Surface {
            guard live else { throw Failure.changed }
            if let control { return try control.resolve(rows) }
            guard let match = rows.first(where: {
                $0.pid == target.pid && $0.number == target.number && $0.layer == 0
            }), match.frame.size == target.frame.size else { throw Failure.changed }
            return match
        }

        func state(_ rows: [Surface], background: Bool) throws -> Object {
            guard live else { throw Failure.changed }
            var state: Object
            if let control, background {
                let match = try control.resolve(rows)
                guard match.frame == target.frame, control.exact else { throw Failure.changed }
                state = ["id": id, "number": match.number, "pid": match.pid, "nativeInput": true,
                         "box": box(match.frame), "active": false, "clear": false,
                         "focus": false, "keyboard": false, "popups": [], "blocked": []]
            } else if let control {
                state = try control.state(rows)
            } else {
                let match = try resolve(rows)
                // No desktop coordinates or input grants for a view-only stream.
                state = ["id": id, "number": match.number, "pid": match.pid, "viewOnly": true,
                         "box": box(CGRect(origin:.zero, size:match.frame.size)),
                         "active": false, "clear": false, "focus": false, "keyboard": false,
                         "popups": [], "blocked": []]
            }
            state["bundleID"] = target.bundle
            state["instance"] = token
            return state
        }

        func restore() { if live { control?.restore() } }
    }

    private var catalog: [String: Entry] = [:]
    private var selected: [Entry] = []
    private var background = false
    private var selectionOrder: [String] = []
    private var browserListed = false
    private let allowControl: Bool
    private let discovery: () throws -> [WindowInventory.Record]

    init(allowControl: Bool = true, discovery: @escaping () throws -> [WindowInventory.Record] = {
        let snapshot = try WindowInventory.snapshot()
        return try WindowInventory.ordered(snapshot, stack: NativeWindows.stack())
    }) {
        self.allowControl = allowControl
        self.discovery = discovery
    }

    // Keep WindowServer's front-to-back ordering. Resolve each visible
    // process once, including applications launched since the previous list.
    static func candidateProcesses(_ rows: [Surface]) -> [Int32] {
        var seen = Set<Int32>()
        return rows.compactMap { row in
            guard row.layer == 0, row.number > 0, row.pid > 0, row.pid != getpid(),
                  !row.frame.isEmpty, seen.insert(row.pid).inserted else { return nil }
            return row.pid
        }
    }

    private func list(_ records: [WindowInventory.Record], nativeInput: Bool) throws -> [Object] {
        let native = records.filter { Self.supports($0.bundle) }
        guard !native.isEmpty else { return [] }
        let rows = try Self.stack()
        let byPID = Dictionary(grouping: native, by: \.pid)
        var items = [UInt32: Object]()
        let trusted = allowControl && AXIsProcessTrusted()
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        for pid in Self.candidateProcesses(rows) {
            guard let peers = byPID[pid], let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, !app.isHidden, !app.isTerminated,
                  let token = WindowInventory.instance(pid: pid),
                  let bundle = app.bundleIdentifier, Self.supports(bundle) else { continue }
            let process = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(process, 0.08)
            var elements: [AXUIElement] = []
            if trusted, ProcessInfo.processInfo.systemUptime < deadline {
                elements = Self.attribute(process, kAXWindowsAttribute) as? [AXUIElement] ?? []
            }
            let anchors = elements.map { element -> WindowInventory.Anchor in
                AXUIElementSetMessagingTimeout(element, 0.06)
                return .init(number: WindowInventory.number(of: element), frame: Self.frame(element))
            }
            for target in peers where target.bundle == bundle {
                guard rows.contains(where: { $0.pid == pid && $0.number == target.number &&
                    $0.layer == 0 && $0.frame == target.frame }),
                    !WindowInventory.auxiliary(target, peers: peers, anchors: anchors,
                                               excluded: { Self.excluded(elements[$0]) }) else { continue }
                var control: Window?
                if let index = WindowInventory.binding(target, anchors: anchors, stack: rows) {
                    let element = elements[index]
                    if Self.normal(element), !nativeInput || anchors[index].number == target.number {
                        control = Window(app, bundle: bundle, process: process, element: element,
                                         number: target.number, original: target.frame,
                                         exact: anchors[index].number != nil)
                    }
                }
                let entry = Entry(app: app, target: target, token: token, control: control)
                catalog[entry.id] = entry
                items[target.number] = ["id": entry.id, "number": target.number, "pid": pid,
                    "width": Int(target.frame.width), "height": Int(target.frame.height),
                    "appName": app.localizedName ?? bundle, "bundleID": bundle, "title": target.title,
                    "instance": token, "viewOnly": control == nil]
            }
        }
        return native.compactMap { items[$0.number] }
    }

    // JXA contributes normal-mode metadata, not an alternate capture inventory.
    // A browser with denied automation, stale bounds or no binding contributes
    // no rows and cannot suppress unrelated applications.
    static func browserItems(_ data: Data, records: [WindowInventory.Record]) -> [Object] {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? Object,
              response["error"] == nil, let items = response["items"] as? [Object] else { return [] }
        var seen = Set<UInt32>()
        return items.filter { item in
            guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 32,
                  id.utf8.allSatisfy({ (48...57).contains($0) }),
                  let pid = item["pid"] as? Int32, let number = item["number"] as? UInt32,
                  let w = item["width"] as? Int, let h = item["height"] as? Int,
                  records.contains(where: { $0.bundle == "com.google.Chrome" && $0.pid == pid &&
                      $0.number == number && Int($0.frame.width) == w && Int($0.frame.height) == h })
            else { return false }
            return seen.insert(number).inserted
        }
    }

    func release() {
        if !background { for window in selected { window.restore() } }
        background = false
        selected.removeAll()
        selectionOrder.removeAll()
        catalog.removeAll()
    }

    private func select(_ ids: [String], request: Object, foreground: ForegroundGrant?) throws {
        guard selected.isEmpty, let width = request["width"] as? Int,
              let height = request["height"] as? Int else { throw Failure.invalid }
        selectionOrder = ids
        let rows = try Self.stack()
        selected = try ids.filter { $0.hasPrefix("w") }.map { id in
            guard let win = catalog[id], try win.resolve(rows).frame == win.target.frame else { throw Failure.changed }
            return win
        }
        if background { return }
        for (i, win) in selected.enumerated() {
            win.control?.foreground = foreground
            try win.control?.resize(width: min(width, Int(win.target.frame.width)),
                                    height: min(height, Int(win.target.frame.height)), offset: i * 8)
        }
    }
}

extension NativeWindows {
    /// Split at most two already-authorized IDs between the existing Chrome
    /// controller and AX. Preserve the order expected by Session.open.
    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data {
        let op = command.op
        if op == "list" || op == "release" {
            release()
            if op == "release" {
                if browserListed { _ = try chrome(command.bytes) }
                browserListed = false
                return Data(#"{"done":true}"#.utf8)
            }
            let records = try discovery()
            var items = try list(records, nativeInput: command.nativeInput)
            let hasChrome = records.contains { $0.bundle == "com.google.Chrome" }
            if browserListed && !hasChrome { _ = try? chrome(Data("{\"op\":\"release\"}\n".utf8)) }
            browserListed = hasChrome
            if hasChrome, let data = try? chrome(command.bytes) {
                items += Self.browserItems(data, records: records)
            }
            let byNumber = Dictionary(grouping: items) { $0["number"] as? UInt32 }
            let ordered = records.compactMap { byNumber[$0.number]?.first }.prefix(128)
            return try JSONSerialization.data(withJSONObject: ["items": Array(ordered)])
        }
        guard !selected.isEmpty || (op == "select" && command.ids.contains(where: { $0.hasPrefix("w") })) else {
            return try chrome(command.bytes)
        }
        guard !command.directInput,
              let request = try JSONSerialization.jsonObject(with: command.bytes) as? Object else {
            throw Failure.invalid
        }
        let id = request["id"] as? String
        let browserIDs = command.ids.filter { !$0.hasPrefix("w") }
        if op == "select" {
            guard selected.isEmpty else { throw Failure.invalid }
            background = command.nativeInput
        }
        guard background == command.nativeInput,
              !background || (browserIDs.isEmpty && ["select", "poll", "drop"].contains(op))
        else { throw Failure.invalid }
        let nativeTarget = selected.first(where: { $0.id == id })
        var browserCommand: Object = ["op":"poll"]
        var focus: Window?
        switch op {
        case "select":
            do { try select(command.ids, request: request, foreground: command.foreground) }
            catch Failure.changed {
                // A reconfiguration may invalidate a catalog immediately after
                // login. Revoke this selection and let the client ask afresh.
                release()
                return Data(#"{"error":"changed"}"#.utf8)
            }
            browserCommand = request
            browserCommand["ids"] = browserIDs
            if !background { focus = selected.first(where: { $0.id == selectionOrder.first })?.control }
        case "drop":
            guard let id else { throw Failure.invalid }
            selectionOrder.removeAll(where: { $0 == id })
            if let nativeTarget {
                if !background { nativeTarget.restore() }
                selected.removeAll(where: { $0.id == id })
                if let remaining = browserIDs.first { browserCommand = ["op":"focus","id":remaining] }
            } else {
                // The browser owns only one slot in a mixed pair.
                _ = try chrome(Data("{\"op\":\"release\"}\n".utf8))
            }
            if !background { focus = selected.first?.control }
        case "poll": break
        default:
            if let nativeTarget {
                guard nativeTarget.live, let control = nativeTarget.control else { throw Failure.invalid }
                if op == "focus" { focus = control }
                if op == "size", let w = request["width"] as? Int, let h = request["height"] as? Int {
                    try control.resize(width: w, height: h, offset: selected.first === nativeTarget ? 0 : 8)
                }
                // Native windows never exceed the 1920-point virtual display.
            } else { browserCommand = request }
        }

        func readChrome(_ object: Object) throws -> [Object] {
            let data = try chrome(JSONSerialization.data(withJSONObject: object) + Data([10]))
            guard let response = try JSONSerialization.jsonObject(with: data) as? Object,
                  let states = response["states"] as? [Object] else { throw Failure.changed }
            return states
        }
        var states = browserIDs.isEmpty ? [] : try readChrome(browserCommand)
        if let focus {
            do { try focus.focus() }
            catch Failure.changed where op == "select" && browserIDs.isEmpty {
                release()
                return Data(#"{"error":"focus"}"#.utf8)
            }
            if !browserIDs.isEmpty { states = try readChrome(["op":"poll"]) }
        }
        if op == "select" || op == "size" { Thread.sleep(forTimeInterval: 0.05) }
        let rows = try Self.stack()
        states.append(contentsOf: try selected.map { try $0.state(rows, background: background) })
        guard states.count == selectionOrder.count,
              states.filter({ $0["active"] as? Bool == true }).count <= 1 else { throw Failure.changed }
        let ordered = try selectionOrder.map { id in
            guard let state = states.first(where: { $0["id"] as? String == id }) else { throw Failure.changed }
            return state
        }
        return try JSONSerialization.data(withJSONObject: ["states":ordered])
    }
}
