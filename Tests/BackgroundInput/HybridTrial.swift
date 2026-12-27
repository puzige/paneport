import AppKit
import ApplicationServices

// This target compiles the same DirectInput implementation as Paneport. Only
// the private fixture's two verified window IDs can enter this trial.
@main @MainActor struct HybridTrial {
    static func address(_ pid: Int32) -> Report {
        let app = AXUIElementCreateApplication(pid)
        func read(_ obj: AXUIElement, _ name: CFString) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(obj, name, &result) == .success else { return nil }
            return result
        }
        guard let value = read(app, kAXFocusedUIElementAttribute as CFString),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return ["field":false] }
        let element = value as! AXUIElement
        let role = read(element, kAXRoleAttribute as CFString) as? String
        let contents = read(element, kAXValueAttribute as CFString) as? String
        let selected = read(element, kAXSelectedTextAttribute as CFString) as? String
        return ["field":role == kAXTextFieldRole || role == kAXComboBoxRole,
                "role":role ?? "none","selected":selected?.isEmpty == false,
                "digit":contents == "7", "chinese":contents == "中文验证", "suffix":contents?.hasSuffix("中文验证") == true]
    }

    static func run(_ trial: Trial) throws {
        guard DirectInput.authorized else { throw Failure("permission") }
        _ = try trial.fixture.request("A")
        _ = try trial.fixture.request("B")
        trial.settle(0.4)
        let setup = try trial.fixture.request()
        try trial.bind(setup)
        guard trial.orderOK(trial.bID), setup.pages["B"]?.state.focused == true,
              let a = setup.pages["A"], let b = setup.pages["B"] else { throw Failure("baseline") }
        func window(_ name: String, _ number: Int, _ page: Page) -> RemoteWindow {
            let r = page.bounds
            return RemoteWindow(id:name, box:.init(x:r.left,y:r.top,width:r.width,height:r.height),
                clear:false,focus:false,active:false,keyboard:false,popups:[],blocked:[],
                number:UInt32(number),pid:setup.pid)
        }
        let first = window("1",trial.aID,a), second = window("2",trial.bID,b)
        let input = DirectInput()
        defer { input.reset() }
        typealias Action = HostInputRequest.Action
        func click(_ state: RemoteWindow) -> Action {
            .click(x:413-state.box.x,y:426-state.box.y,button:0,count:1,mods:0)
        }
        func send(_ action: Action, _ target: RemoteWindow) -> String? {
            let request = HostInputRequest(id:target.id,number:target.number,box:target.box,action:action)
            return input.send(request, to: target)
        }
        let rejected = send(click(first), first)
        trial.settle(0.12)
        let check = try trial.fixture.request()
        guard rejected == "focus", trial.orderOK(trial.bID),
              check.pages["B"]?.state.focused == true,
              check.pages["A"]?.state.diff(a.state).isEmpty == true,
              check.pages["B"]?.state.diff(b.state).isEmpty == true
        else { throw Failure("same-process guard \(rejected ?? "delivered") order=\(trial.orderOK(trial.bID)) frontB=\(check.pages["B"]?.state.focused == true)") }
        trial.reports.append(["foregroundChrome":"blocked"])
        trial.shield.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        trial.settle(0.35)
        let cover = trial.shield.windowNumber
        trial.expected = getpid()
        guard trial.shield.isKeyWindow, trial.orderOK(cover),
              trial.shield.frame.contains(CGRect(x:b.bounds.left, y:Int(trial.deskHeight)-b.bounds.top-b.bounds.height,
                                                 width:b.bounds.width,height:b.bounds.height))
        else { throw Failure("shield") }
        let lost = trial.shield.lostKey
        trial.busy = true
        defer { trial.busy = false }
        func assertSafe() throws {
            trial.monitor(cover)
            guard !trial.frontChanged, !trial.stackChanged, trial.shield.isKeyWindow,
                  trial.shield.lostKey == lost, trial.shield.events == 0 else { throw Failure("foreground changed front=\(trial.frontChanged) stack=\(trial.stackChanged) shield=\(trial.shield.isKeyWindow) lost=\(trial.shield.lostKey - lost) events=\(trial.shield.events) browser=\(trial.fixture.registered?.isActive == true)") }
        }
        for (name, target) in [("A", first), ("B", second)] {
            let other = name == "A" ? "B" : "A"
            let sibling = name == "A" ? second : first
            var previous = try trial.fixture.request()
            let steps: [(String, Action)] = [
                ("click",click(target)), ("digit",.key(code:26,mods:0)),
                ("selectAll",.key(code:0,mods:8)), ("chinese",.text("中文验证")),
                ("address",.key(code:37,mods:8)), ("addressDigit",.key(code:26,mods:0)),
                ("addressAll",.key(code:0,mods:8)), ("addressChinese",.text("中文验证")),
                ("escape",.key(code:53,mods:0))
            ]
            for (label, action) in steps {
                try assertSafe()
                let error = send(action, target)
                trial.settle(0.16,cover:cover)
                let now = try trial.fixture.request { trial.monitor(cover) }
                guard let page = now.pages[name], let original = previous.pages[name],
                      let back = now.pages[other], let old = previous.pages[other] else { throw Failure("gone") }
                let diff = page.state.diff(original.state)
                let missed = back.state.diff(old.state)
                trial.reports.append(["target":name,"step":label,"error":error ?? "",
                    "events":diff,"wrong":missed,"correct":page.state.correct == true, "suffix":page.state.suffix == true,"sel":page.state.selected == true,
                    "ax":address(setup.pid)])
                try assertSafe()
                let ax = address(setup.pid)
                let valid: Bool
                switch label {
                case "click": valid = diff["click"] == 1 && diff["offPoint"] == nil
                case "digit": valid = diff["letters"] == 1
                case "selectAll": valid = page.state.selected == true
                case "chinese": valid = page.state.correct == true
                case "address": valid = ax["field"] as? Bool == true && ax["selected"] as? Bool == true
                case "addressDigit": valid = ax["digit"] as? Bool == true
                case "addressAll": valid = ax["selected"] as? Bool == true
                case "addressChinese": valid = ax["chinese"] as? Bool == true && page.state.correct == true
                default: valid = page.state.correct == true
                }
                guard error == nil, valid else { throw Failure("rejected " + name + " " + label) }
                guard missed.isEmpty else { throw Failure("non-target input") }
                previous = now
            }
            let wrong = send(.key(code:26,mods:0), sibling)
            trial.settle(0.10,cover:cover)
            let after = try trial.fixture.request()
            guard wrong == "focus", after.pages.allSatisfy({ key,page in
                guard let original = previous.pages[key] else { return false }
                return page.state.diff(original.state).isEmpty
            }) else { throw Failure("cross-window key") }
            try assertSafe()
        }
        trial.reports.append(["samples":trial.samples,"crossWindowKeysBlocked":2,"shieldEvents":trial.shield.events])
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let bundled = Bundle.main.bundleIdentifier == "io.paneport.hybridtrial"
        var result: Report = ["native":CGPreflightPostEventAccess(), "ax":AXIsProcessTrusted()]
        if !CommandLine.arguments.contains("--check") {
            do {
                let trial = try Trial()
                defer { trial.finish(); result["trials"] = trial.reports }
                try run(trial)
                result["finished"] = true
            } catch { result["failure"] = String(describing:error) }
        }
        let data = try! JSONSerialization.data(withJSONObject:result,options:.sortedKeys)
        if bundled {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("io.paneport.hybridtrial.json")
            try! data.write(to:path,options:.atomic)
        } else { FileHandle.standardOutput.write(data + Data([10])) }
        if result["failure"] != nil { exit(1) }
    }
}
