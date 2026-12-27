import AppKit

// Two disposable local pages, attached through the child process's private pipe.
// Never attach to another instance of Chrome. No button presses or global posts.
@main @MainActor struct HoverTrial {
    static func run(_ t: Trial) throws {
        _ = try t.fixture.request("A")
        _ = try t.fixture.request("B")
        let setup = try t.fixture.request("hoverSetup")
        t.settle(0.35)
        try t.bind(setup)
        t.shield.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        t.settle(0.30)
        let cover = t.shield.windowNumber
        t.expected = getpid()
        t.busy = true
        defer { t.busy = false }
        guard t.orderOK(cover), t.shield.isKeyWindow, let b = setup.pages["B"]?.bounds,
              t.shield.frame.contains(NSRect(x:b.left,y:Int(t.deskHeight)-b.top-b.height,width:b.width,height:b.height))
        else { throw Failure("shield") }
        let lost = t.shield.lostKey
        let mouse = NSEvent.mouseLocation
        if DirectInput.authorized {
            let input = DirectInput()
            let target = RemoteWindow(id:"2", box:.init(x:b.left,y:b.top,width:b.width,height:b.height),
                                      clear:false,focus:false,active:false,keyboard:false,popups:[],blocked:[],
                                      number:UInt32(t.bID),pid:setup.pid)
            let base = try t.fixture.request()
            // B is the frontmost window within the test application, under our shield.
            for (x, expected) in [(120,"hand"),(240,"text")] {
                let request = HostInputRequest(id:target.id,number:target.number,box:target.box,
                                               action:.hover(x:x,y:216))
                for _ in 0..<5 {
                    guard input.send(request, to:target) == nil else { throw Failure("AX unavailable") }
                    if input.hoverCursor == expected { break }
                    t.settle(0.12,cover:cover)
                }
                guard input.hoverCursor == expected else { throw Failure("AX shape " + (input.hoverCursor ?? "-")) }
            }
            let end = try t.fixture.request()
            for (name,p) in base.pages {
                guard let after = end.pages[name], after.state.diff(p.state).isEmpty,
                      after.state.moves == p.state.moves else { throw Failure("AX changed page") }
            }
            print("Read-only role check passed under independent cover")
        } else { print("Read-only role check skipped (permission missing)") }
        var previous = try t.fixture.request()
        var times = [Double](), targetFocus = 0, otherFocus = 0
        for i in 0..<48 {
            let name = (i/2)%2 == 0 ? "A" : "B"
            let other = name == "A" ? "B" : "A"
            let link = i%2 == 0
            let step = (link ? "link" : "field") + name
            let start = ProcessInfo.processInfo.systemUptime
            var now = try t.fixture.request(step) { t.monitor(cover) }
            while now.pages[name]?.state.moves == previous.pages[name]?.state.moves,
                  ProcessInfo.processInfo.systemUptime - start < 0.3 {
                now = try t.fixture.request { t.monitor(cover) }
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            guard let s = now.pages[name]?.state, let a = previous.pages[name]?.state,
                  let sibling = now.pages[other]?.state, let old = previous.pages[other]?.state else { throw Failure("missing") }
            guard s.moves == (a.moves ?? 0) + 1, s.link == link, s.lit == link,
                  s.cursor == (link ? "pointer" : "text"), s.px == (link ? 120 : 240), s.py == 120
            else { throw Failure("\(step) \(s.moves ?? -1) \(s.cursor ?? "-") \(s.link == true) \(s.lit == true)") }
            let changed = s.diff(a), unchanged = sibling.diff(old)
            targetFocus += (changed["focus"] ?? 0) + (changed["blur"] ?? 0)
            otherFocus += (unchanged["focus"] ?? 0) + (unchanged["blur"] ?? 0)
            guard Set(changed.keys).isSubset(of: ["focus","blur"]),
                  Set(unchanged.keys).isSubset(of: ["focus","blur"]), old.moves == sibling.moves,
                  old.link == sibling.link, NSEvent.mouseLocation == mouse,
                  !t.frontChanged, !t.stackChanged, t.shield.events == 0, lost == t.shield.lostKey
            else { throw Failure("interference at step \(i), target=\(s.diff(a)) other=\(sibling.diff(old)) moved=\(mouse != NSEvent.mouseLocation) front=\(t.frontChanged) stack=\(t.stackChanged) siblingMoved=\(old.moves != sibling.moves)") }
            guard elapsed < 0.5 else { throw Failure("slow page response at step \(i): \(elapsed) seconds") }
            times.append(elapsed * 1000)
            previous = now
            t.settle(max(0.001, 0.033 - elapsed), cover: cover)
        }
        times.sort()
        print("moves=\(times.count) foregroundSamples=\(t.samples) wrong=0 targetFocus=\(targetFocus) otherFocus=\(otherFocus) medianMs=\(times[23]) p95Ms=\(times[45])")
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        do {
            let trial = try Trial()
            defer { trial.finish() }
            try run(trial)
        } catch {
            print(error)
            exit(1)
        }
    }
}
