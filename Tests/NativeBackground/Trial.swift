// Opt-in, fixed-action trial. It has no listener, configurable coordinates,
// target PID, text argument, clipboard access, or capture implementation.
import AppKit
import ApplicationServices

func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    preconditionFailure()
}

@main @MainActor struct NativeTrial {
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
    static func document(_ e: AXUIElement) -> String? {
        guard let v = get(e, "AXDocument") else { return nil }
        if let uri = v as? URL { return uri.absoluteString }
        return v as? String ?? "unknown"
    }

    static func candidate(_ field: AXUIElement, _ w: AXUIElement, _ target: TrialTarget) -> Bool {
        guard belongs(field, w), let role = get(field, "AXRole") as? String,
              get(field, "AXSubrole") as? String != "AXSecureTextField",
              get(field, "AXProtectedContent") as? Bool != true,
              get(field, "AXEnabled") as? Bool == true else { return false }
        let hints = ["AXPlaceholderValue","AXTitle","AXDescription"].compactMap { get(field,$0) as? String }
        return target.matches(role:role, subrole:get(field,"AXSubrole") as? String, hints:hints,
                              windowTitle:target == .feishu ? "" : get(w,"AXTitle") as? String ?? "",
                              windowDocument:target == .feishu ? nil : document(w),
                              fieldDocument:target == .feishu ? nil : document(field))
    }

    // Only fixed labels and capabilities leave the test Mac. In particular,
    // do not print focused element values, window titles or document paths.
    static func inspectFocus(_ process: AXUIElement, _ target: TrialTarget) {
        guard let field = node(process,"AXFocusedUIElement"),
              let role = get(field,"AXRole") as? String else { print("focus unavailable"); return }
        let textRoles = ["AXTextField","AXSearchField","AXComboBox","AXTextArea"]
        guard textRoles.contains(role) else {
            print("focus", role == "AXWindow" ? "window" : "other")
            return
        }
        guard get(field,"AXSubrole") as? String != "AXSecureTextField",
              get(field,"AXProtectedContent") as? Bool != true,
              let w = node(field,"AXWindow") else { print("focus unavailable"); return }
        func writable(_ key: String) -> Bool {
            var flag = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(field,key as CFString,&flag) == .success && flag.boolValue
        }
        var attributes: CFArray?
        let ranges = AXUIElementCopyParameterizedAttributeNames(field,&attributes) == .success &&
            (attributes as? [String])?.contains("AXRangeForPosition") == true
        print("focus",role,"searchRole",get(field,"AXSubrole") as? String == "AXSearchField",
              "knownTarget",candidate(field,w,target),"rangeAtPoint",ranges,
              "canSelect",writable("AXSelectedTextRange"),"canEdit",writable("AXSelectedText"))
    }

    @discardableResult
    static func inspect(_ target: TrialTarget, exercise: Bool) -> Bool {
        let bundle = target.rawValue
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let app = apps.first, !app.isHidden, !app.isTerminated else {
            print(target.label, "not available"); return false
        }
        let p = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(p, 0.12)
        let windows = get(p, "AXWindows") as? [AXUIElement] ?? []
        print(target.label, "windows", windows.count, "background", !app.isActive)
        if !exercise { inspectFocus(p,target) }
        var truncated = false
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
                    if candidate(n, w, target), !candidates.contains(where: { CFEqual($0.1,n) }) {
                        matches += 1
                        candidates.append((w,n))
                    }
                }
                if !["AXStaticText","AXImage","AXTextArea","AXLink"].contains(role),
                   let children = get(n,"AXChildren") as? [AXUIElement] {
                    if children.count > 1200 - queue.count { truncated = true }
                    queue += children.prefix(1200 - queue.count)
                }
            }
            if seen < queue.count { truncated = true }
            let untitled = target != .feishu && TrialTarget.scratchName(get(w,"AXTitle") as? String ?? "") != nil
            print("exact", WindowInventory.number(of: w) != nil, "untitled", untitled,
                  "fields", fields, "areas", areas, "scrollAreas", scrolls, "candidates", matches)
        }
        if truncated { print("incomplete scan") }
        guard exercise, !truncated, candidates.count == 1, let (w, field) = candidates.first,
              let number = WindowInventory.number(of: w), let frame = rect(w), WindowInventory.supportedSize(frame),
              let fieldFrame = rect(field), frame.contains(fieldFrame), fieldFrame.width >= 8, fieldFrame.height >= 8,
              candidate(field, w, target), get(field,"AXValue") as? String == "",
              let front = NSWorkspace.shared.frontmostApplication, front != app, !app.isActive,
              let token = WindowInventory.instance(pid: app.processIdentifier) else {
            if exercise { print("no unique empty test editor, stopped") }; return false
        }
        let pid = app.processIdentifier
        let box = RemoteBox(x:Int(frame.minX), y:Int(frame.minY), width:Int(frame.width), height:Int(frame.height))
        let state = RemoteWindow(id:NativeWindows.identifier(pid,number), box:box, clear:false,focus:false,
            active:false,keyboard:false,popups:[],blocked:[],number:number,pid:pid,bundleID:bundle,instance:token,nativeInput:true)
        let x = Int(fieldFrame.midX - frame.minX), y = Int(fieldFrame.midY - frame.minY)
        var switched = false
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main
        ) { _ in MainActor.assumeIsolated { switched = true } }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        func stable() -> Bool {
            !switched && NSWorkspace.shared.frontmostApplication == front && !app.isActive && !app.isTerminated &&
                WindowInventory.number(of:w) == number && rect(w) == frame && belongs(field,w)
        }
        func editorReady() -> Bool {
            stable() && node(p,"AXFocusedUIElement").map { CFEqual($0, field) } == true &&
                node(p,"AXFocusedWindow").map { CFEqual($0,w) } == true
        }
        var expectedText = ""
        func matchesText(_ value: String) -> Bool {
            get(field,"AXNumberOfCharacters") as? Int == value.utf16.count && get(field,"AXValue") as? String == value
        }
        let sink = DirectInput(editorConstraint: { hit in
            CFEqual(hit, field) && editorReady() && rect(field) == fieldFrame &&
                candidate(field,w,target) && matchesText(expectedText)
        })
        defer { sink.reset() }
        func send(_ fields: [String:Any]) -> Bool {
            var cmd = fields
            cmd["op"] = "input"; cmd["id"] = state.id; cmd["number"] = state.number
            cmd["box"] = ["x":box.x,"y":box.y,"width":box.width,"height":box.height]
            guard editorReady(), let request = try? HostInputRequest(cmd, for:state) else { return false }
            if let reason = sink.send(request,to:state) { print("refused", reason); return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            return stable()
        }
        guard editorReady(), rect(field) == fieldFrame, candidate(field,w,target), matchesText(""),
              let start = range(field,"AXSelectedTextRange"), start.location == 0, start.length == 0,
              send(["kind":"click","x":x,"y":y,"button":0,"count":1,"mods":0]), editorReady(),
              matchesText("") else { print("caret unconfirmed"); return false }
        print("empty caret verified")
        let text = "窗口验证"
        guard send(["kind":"text","text":text]), editorReady(), matchesText(text)
        else { print("text unconfirmed"); return false }
        expectedText = text
        print("text matched")
        guard send(["kind":"key","code":0,"mods":8]), editorReady(), matchesText(text),
              let selected = range(field,"AXSelectedTextRange"), selected.location == 0,
              selected.length == text.utf16.count else { print("selection unconfirmed"); return false }
        print("select all matched")
        guard editorReady(), matchesText(text),
              send(["kind":"key","code":51,"mods":0]), editorReady(), matchesText("")
        else { print("clear unconfirmed"); return false }
        print("empty restored")
        // An empty field cannot prove scrolling. A wheel event here may
        // instead change an unrelated parent list.
        return stable()
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let op = CommandLine.arguments.dropFirst().first ?? "inspect"
        if op == "permission" {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
            return
        }
        guard DirectInput.authorized else { print("missing accessibility"); exit(2) }
        if op == "inspect" {
            for target in TrialTarget.allCases { inspect(target, exercise:false) }
            return
        }
        let markers: [String:TrialTarget] = [
            "check-search":.feishu, "check-ide":.ide,
            "test-search":.feishu, "test-ide":.ide
        ]
        if let target = markers[op] {
            guard markedTrial(target, exercise:op.hasPrefix("test-"), requestTree:target == .ide)
            else { exit(3) }
            return
        }
        let actions: [String:TrialTarget] = ["search":.feishu,"scratch":.antigravity,"ide-scratch":.ide]
        guard let target = actions[op], inspect(target, exercise:true) else { exit(3) }
        print("foreground stable")
    }
}
