import AppKit
import ApplicationServices

// Use only after the user has typed the designated marker into the test
// control. Never infer an editor from the coordinates or the last used app.
extension NativeTrial {
    private static func attribute(_ element: AXUIElement, _ key: String) -> (AXError, CFTypeRef?) {
        var v: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, key as CFString, &v)
        return (error, v)
    }

    private static func matchesDocument(_ element: AXUIElement, _ name: String) -> Bool {
        let (error, value) = attribute(element, "AXDocument")
        if error == .attributeUnsupported || error == .noValue { return true }
        guard error == .success, let value,
              let url = (value as? URL)?.absoluteString ?? (value as? String) else { return false }
        return url.isEmpty || url.lowercased() == "untitled:" + name
    }

    private static func markerPoint(_ field: AXUIElement, in bounds: CGRect,
                                    process: AXUIElement, length: Int) -> CGPoint? {
        // A click into blank space after a short query would leave the caret
        // at the end. Pick a position within the text with an AX round trip.
        var span = CFRange(location: 1, length: 1)
        var value: CFTypeRef?
        var points: [CGPoint] = []
        if let param = AXValueCreate(.cfRange, &span),
           AXUIElementCopyParameterizedAttributeValue(field, "AXBoundsForRange" as CFString, param, &value) == .success,
           let v = value, CFGetTypeID(v) == AXValueGetTypeID() {
            var r = CGRect.zero
            if AXValueGetValue(v as! AXValue, .cgRect, &r) {
                points.append(CGPoint(x:r.midX, y:r.midY))
            }
        }
        for dx: CGFloat in [10, 20, 32, 5] {
            points.append(CGPoint(x:bounds.minX + dx, y:bounds.midY))
            points.append(CGPoint(x:bounds.minX + dx, y:bounds.minY + 10))
        }
        for point in points {
            var p = CGPoint(x:point.x.rounded(), y:point.y.rounded())
            guard bounds.contains(p), let param = AXValueCreate(.cgPoint, &p),
                  AXUIElementCopyParameterizedAttributeValue(field, "AXRangeForPosition" as CFString,
                                                           param, &value) == .success,
                  let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { continue }
            var r = CFRange()
            var hit: AXUIElement?
            if AXValueGetValue(v as! AXValue, .cfRange, &r), (0..<length).contains(r.location),
               AXUIElementCopyElementAtPosition(process,Float(p.x),Float(p.y),&hit) == .success,
               let hit, CFEqual(hit,field) { return p }
        }
        return nil
    }

    static func markedTrial(_ target: TrialTarget, exercise: Bool, requestTree: Bool) -> Bool {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:target.rawValue)
        guard apps.count == 1, let app = apps.first, !app.isHidden, !app.isTerminated,
              let marker = target.marker, let front = NSWorkspace.shared.frontmostApplication,
              let instance = WindowInventory.instance(pid:app.processIdentifier) else {
            print("background instance unavailable"); return false
        }
        let pid = app.processIdentifier
        let process = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(process,0.1)
        guard !app.isActive, front != app else {
            if !exercise { inspectFocus(process,target) }
            print("target is in foreground"); return false
        }
        let manual = "AXManualAccessibility" as CFString
        var changedTree = false
        var activated = false
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main
        ) { _ in MainActor.assumeIsolated { activated = true } }
        defer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            if changedTree && !app.isTerminated && WindowInventory.instance(pid:pid) == instance {
                let result = AXUIElementSetAttributeValue(process,manual,kCFBooleanFalse)
                print("accessibility tree restored",result == .success && get(process,"AXManualAccessibility") as? Bool == false)
            }
        }
        if requestTree && target == .ide {
            let old = get(process,"AXManualAccessibility") as? Bool
            if old == false {
                changedTree = AXUIElementSetAttributeValue(process,manual,kCFBooleanTrue) == .success
                if changedTree { RunLoop.current.run(until:Date().addingTimeInterval(0.65)) }
            }
            print("accessibility tree",old == nil ? "unknown" : (old == true ? "existing" : (changedTree ? "temporary" : "unavailable")))
        }
        let (status, focus) = attribute(process,"AXFocusedUIElement")
        guard status == .success, let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else {
            if !exercise { inspect(target,exercise:false) }
            print("no confirmed focused element", status.rawValue); return false
        }
        let field = focus as! AXUIElement
        AXUIElementSetMessagingTimeout(field,0.06)
        inspectFocus(process,target)
        guard let w = node(field,"AXWindow"), let number = WindowInventory.number(of:w),
              let frame = rect(w), WindowInventory.supportedSize(frame),
              let bounds = rect(field) else {
            print("no exact field geometry"); return false
        }
        let standard = get(w,"AXSubrole") as? String == "AXStandardWindow"
        let searchDialog = target == .feishu && get(w,"AXSubrole") as? String == "AXDialog"
            && get(w,"AXModal") as? Bool == false && get(w,"AXFullScreen") as? Bool == false
        let keyWindow = node(process,"AXFocusedWindow").map { CFEqual($0,w) } == true
        let scratch = TrialTarget.scratchName(get(w,"AXTitle") as? String ?? "")
        print("standard",standard,"key window",keyWindow,"untitled",scratch != nil,
              "contained",frame.contains(bounds),"sized",bounds.width >= 5 && bounds.height >= 5,
              "enabled",get(field,"AXEnabled") as? Bool == true)
        guard bounds.width >= 5, bounds.height >= 5, frame.contains(bounds) else { return false }
        func bound() -> Bool {
            guard !activated, !app.isActive, !app.isTerminated, !app.isHidden,
                  NSWorkspace.shared.frontmostApplication == front,
                  WindowInventory.instance(pid:pid) == instance, WindowInventory.number(of:w) == number,
                  rect(w) == frame, rect(field) == bounds, belongs(field,w),
                  node(process,"AXFocusedWindow").map({ CFEqual($0,w) }) == true,
                  node(process,"AXFocusedUIElement").map({ CFEqual($0,field) }) == true,
                  get(field,"AXEnabled") as? Bool == true,
                  get(field,"AXSubrole") as? String != "AXSecureTextField",
                  get(field,"AXProtectedContent") as? Bool != true,
                  let role = get(field,"AXRole") as? String else { return false }
            if target == .feishu {
                return searchDialog && get(w,"AXSubrole") as? String == "AXDialog" &&
                    get(w,"AXModal") as? Bool == false && get(w,"AXFullScreen") as? Bool == false &&
                    ["AXTextArea","AXTextField","AXSearchField","AXComboBox"].contains(role)
            }
            guard target == .ide, role == "AXTextArea", let scratch,
                  TrialTarget.scratchName(get(w,"AXTitle") as? String ?? "") == scratch,
                  matchesDocument(w,scratch), matchesDocument(field,scratch) else { return false }
            return ["AXTitle","AXDescription","AXPlaceholderValue"].contains { key in
                let text = (get(field,key) as? String ?? "").lowercased()
                return text.hasPrefix("editor content") || text.hasPrefix("编辑器内容")
            }
        }
        func sameText(_ expected: String) -> Bool {
            guard get(field,"AXNumberOfCharacters") as? Int == expected.utf16.count,
                  let value = get(field,"AXValue") as? String else { return false }
            return value.utf8.elementsEqual(expected.utf8)
        }
        func selection(_ start: Int,_ length: Int) -> Bool {
            guard let r = range(field,"AXSelectedTextRange") else { return false }
            return r.location == start && r.length == length
        }
        guard standard || searchDialog, keyWindow, bound() else { print("no safe field binding"); return false }
        let length = marker.utf16.count
        guard get(field,"AXNumberOfCharacters") as? Int == length,
              let value = get(field,"AXValue") as? String, target.markerMatches(value,count:length),
              selection(length,0) else { print("marker or end caret missing"); return false }
        guard let point = markerPoint(field,in:bounds,process:process,length:length) else {
            print("no verifiable caret point"); return false
        }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(process,Float(point.x),Float(point.y),&hit) == .success,
              let hit, CFEqual(hit,field) else { print("different hit control"); return false }
        print("marker and hit confirmed")
        guard exercise else { return true }
        let box = RemoteBox(x:Int(frame.minX),y:Int(frame.minY),width:Int(frame.width),height:Int(frame.height))
        let state = RemoteWindow(id:NativeWindows.identifier(pid,number),box:box,clear:false,focus:false,
            active:false,keyboard:false,popups:[],blocked:[],number:number,pid:pid,bundleID:target.rawValue,
            instance:instance,nativeInput:true)
        var expected = marker
        let sink = DirectInput(editorConstraint: { CFEqual($0,field) && bound() && sameText(expected) })
        defer { sink.reset() }
        func send(_ action: [String:Any]) -> Bool {
            var cmd = action
            cmd["op"]="input"; cmd["id"]=state.id; cmd["number"]=number
            cmd["box"]=["x":box.x,"y":box.y,"width":box.width,"height":box.height]
            guard bound(), sameText(expected), let req = try? HostInputRequest(cmd,for:state) else { return false }
            if let reason = sink.send(req,to:state) { print("refused",reason); return false }
            RunLoop.main.run(until:Date().addingTimeInterval(0.3))
            return bound()
        }
        guard selection(length,0),
              send(["kind":"click","x":Int(point.x)-box.x,"y":Int(point.y)-box.y,"button":0,"count":1,"mods":0]),
              let caret = range(field,"AXSelectedTextRange"), (0..<length).contains(caret.location),
              caret.length == 0, sameText(marker) else { print("caret movement unconfirmed"); return false }
        print("caret moved")
        let all: [String:Any] = ["kind":"key","code":0,"mods":8]
        guard send(all), selection(0,length), sameText(marker) else { print("selection unconfirmed"); return false }
        print("select all matched")
        let text = "窗口验证"
        guard selection(0,length), send(["kind":"text","text":text]), sameText(text),
              selection(text.utf16.count,0) else { print("text unconfirmed"); return false }
        expected = text
        print("text matched")
        guard send(all), selection(0,text.utf16.count), sameText(text),
              send(["kind":"key","code":51,"mods":0]), sameText(""), selection(0,0) else {
            print("clear unconfirmed"); return false
        }
        print("empty restored, foreground stable")
        return true
    }
}
