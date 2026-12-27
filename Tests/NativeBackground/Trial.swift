// Opt-in, fixed-action trial. It has no listener, configurable coordinates,
// target PID, text argument, clipboard access, or capture implementation.
import AppKit
import ApplicationServices

func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    preconditionFailure()
}

@main @MainActor struct NativeTrial {
    static let lark = "com.electron.lark"
    static let ide = "com.google.antigravity"

    static func get(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v
    }
    static func node(_ e: AXUIElement, _ key: String) -> AXUIElement? {
        guard let v = get(e, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func rect(_ e: AXUIElement) -> CGRect? {
        guard let p = get(e, "AXPosition"), let s = get(e, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    static func range(_ e: AXUIElement, _ key: String) -> CFRange? {
        guard let value = get(e, key), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &r) ? r : nil
    }
    static func belongs(_ field: AXUIElement, _ w: AXUIElement) -> Bool {
        guard let window = node(field, "AXWindow") else { return false }
        return CFEqual(window, w)
    }
    static func scratch(_ w: AXUIElement) -> Bool {
        let label = (get(w, "AXTitle") as? String ?? "").lowercased()
        return ["untitled-", "未命名-", "无标题-"].contains { label.hasPrefix($0) } &&
            (get(w, "AXDocument") as? String ?? "").isEmpty
    }
    static func candidate(_ field: AXUIElement, _ w: AXUIElement, _ bundle: String) -> Bool {
        guard belongs(field, w), let role = get(field, "AXRole") as? String,
              get(field, "AXSubrole") as? String != "AXSecureTextField",
              get(field, "AXEnabled") as? Bool != false else { return false }
        let hints = ["AXPlaceholderValue","AXTitle","AXDescription"].compactMap {
            (get(field, $0) as? String)?.lowercased()
        }
        if bundle == lark {
            return ["AXTextField", "AXSearchField", "AXComboBox"].contains(role) &&
                (get(field, "AXSubrole") as? String == "AXSearchField" ||
                 hints.contains { $0 == "搜索" || $0 == "search" || $0.hasPrefix("搜索 ") || $0.hasPrefix("search ") })
        }
        return bundle == ide && scratch(w) && role == "AXTextArea" &&
            hints.contains { $0.contains("editor content") || $0.contains("编辑器内容") }
    }

    static func inspect(_ bundle: String, exercise: Bool) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let app = apps.first, !app.isHidden, !app.isTerminated else {
            print("not available"); return
        }
        let p = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(p, 0.12)
        let windows = get(p, "AXWindows") as? [AXUIElement] ?? []
        print(bundle == lark ? "Feishu" : "Antigravity", "windows", windows.count, "background", !app.isActive)
        var candidates = [(AXUIElement, AXUIElement)]()
        for w in windows where get(w, "AXSubrole") as? String == "AXStandardWindow" {
            var fields = 0, areas = 0, scrolls = 0, matches = 0, seen = 0
            let end = ContinuousClock.now + .seconds(3)
            var queue = [w]
            if let f = node(p, "AXFocusedUIElement"), belongs(f, w) { queue.append(f) }
            while seen < min(queue.count, 1200), ContinuousClock.now < end {
                let n = queue[seen]; seen += 1
                guard let role = get(n, "AXRole") as? String else { continue }
                if role == "AXScrollArea" { scrolls += 1 }
                if ["AXTextField","AXSearchField","AXComboBox","AXTextArea"].contains(role) {
                    if role == "AXTextArea" { areas += 1 } else { fields += 1 }
                    if candidate(n, w, bundle), !candidates.contains(where: { CFEqual($0.1,n) }) {
                        matches += 1
                        candidates.append((w,n))
                    }
                }
                if queue.count < 1200, !["AXStaticText","AXImage","AXTextArea","AXLink"].contains(role),
                   let children = get(n,"AXChildren") as? [AXUIElement] {
                    queue += children.prefix(1200 - queue.count)
                }
            }
            print("exact", WindowInventory.number(of: w) != nil, "scratch", bundle == ide && scratch(w),
                  "fields", fields, "areas", areas, "scrollAreas", scrolls, "candidates", matches)
        }
        guard exercise, candidates.count == 1, let (w, field) = candidates.first,
              let number = WindowInventory.number(of: w), let frame = rect(w),
              let fieldFrame = rect(field), frame.contains(fieldFrame), fieldFrame.width >= 8, fieldFrame.height >= 8,
              candidate(field, w, bundle), get(field,"AXValue") as? String == "",
              let front = NSWorkspace.shared.frontmostApplication, front != app, !app.isActive,
              let token = WindowInventory.instance(pid: app.processIdentifier) else {
            if exercise { print("no unique empty test editor, stopped") }; return
        }
        let pid = app.processIdentifier
        let box = RemoteBox(x:Int(frame.minX), y:Int(frame.minY), width:Int(frame.width), height:Int(frame.height))
        let state = RemoteWindow(id:NativeWindows.identifier(pid,number), box:box, clear:false,focus:false,
            active:false,keyboard:false,popups:[],blocked:[],number:number,pid:pid,bundleID:bundle,instance:token,nativeInput:true)
        let x = Int(fieldFrame.midX - frame.minX), y = Int(fieldFrame.midY - frame.minY)
        let sink = DirectInput()
        var switched = false
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main
        ) { _ in MainActor.assumeIsolated { switched = true } }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(observer); sink.reset() }
        func stable() -> Bool {
            !switched && NSWorkspace.shared.frontmostApplication == front && !app.isActive && !app.isTerminated &&
                WindowInventory.number(of:w) == number && rect(w) == frame && belongs(field,w)
        }
        func editorReady() -> Bool {
            stable() && node(p,"AXFocusedUIElement").map { CFEqual($0, field) } == true &&
                node(p,"AXFocusedWindow").map { CFEqual($0,w) } == true
        }
        func send(_ fields: [String:Any]) -> Bool {
            var cmd = fields
            cmd["op"] = "input"; cmd["id"] = state.id; cmd["number"] = state.number
            cmd["box"] = ["x":box.x,"y":box.y,"width":box.width,"height":box.height]
            guard stable(), let request = try? HostInputRequest(cmd, for:state) else { return false }
            if let reason = sink.send(request,to:state) { print("refused", reason); return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            return stable()
        }
        guard stable(), rect(field) == fieldFrame, candidate(field,w,bundle), get(field,"AXValue") as? String == "",
              send(["kind":"click","x":x,"y":y,"button":0,"count":1,"mods":0]), editorReady(),
              get(field,"AXValue") as? String == "" else { print("click unconfirmed"); return }
        print("click focus confirmed")
        let text = "窗口验证"
        guard send(["kind":"text","text":text]), editorReady(), get(field,"AXValue") as? String == text
        else { print("text unconfirmed"); return }
        print("text matched")
        guard send(["kind":"key","code":0,"mods":8]), editorReady(), get(field,"AXValue") as? String == text,
              let selected = range(field,"AXSelectedTextRange"), selected.location == 0,
              selected.length == text.utf16.count else { print("selection unconfirmed"); return }
        print("select all matched")
        guard editorReady(), get(field,"AXValue") as? String == text,
              send(["kind":"key","code":51,"mods":0]), editorReady(), get(field,"AXValue") as? String == ""
        else { print("clear unconfirmed"); return }
        print("empty restored")
        // An empty field cannot prove scrolling. A wheel event here may
        // instead change an unrelated parent list.
        print("foreground stable",stable())
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let op = CommandLine.arguments.dropFirst().first ?? "inspect"
        if op == "permission" {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
            return
        }
        guard DirectInput.authorized else { print("missing accessibility"); return }
        switch op {
        case "inspect": inspect(lark, exercise:false); inspect(ide, exercise:false)
        case "search": inspect(lark, exercise:true)
        case "scratch": inspect(ide, exercise:true)
        default: break
        }
    }
}
