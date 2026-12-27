import AppKit
import ApplicationServices

// Test only. No command line PID, coordinates, user data directory, key or URL.
struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}
struct Reading: Decodable {
    let down, up, click, key, release, input, focus, blur, other, meta, offPoint, chars, letters: Int
    let focused, field: Bool
    let correct, suffix, selected: Bool?
    let moves, px, py: Int?
    let link, lit: Bool?
    let cursor: String?
    func diff(_ base: Reading) -> [String: Int] {
        ["down":down-base.down, "up":up-base.up, "click":click-base.click,
         "key":key-base.key, "release":release-base.release, "input":input-base.input,
         "chars":chars-base.chars, "letters":letters-base.letters,
         "offPoint":offPoint-base.offPoint, "meta":meta-base.meta, "focus":focus-base.focus, "blur":blur-base.blur, "other":other-base.other]
            .filter { $0.value != 0 }
    }
}
struct Page: Decodable {
    struct Bounds: Decodable {
        let left, top, width, height: Int
        var rect: CGRect { CGRect(x: left, y: top, width: width, height: height) }
    }
    let bounds: Bounds
    let state: Reading
}
struct Sample: Decodable {
    let pid: Int32
    let pages: [String: Page]
}
typealias Report = [String: Any]

@MainActor
final class Fixture {
    let proc = Process(), input = Pipe(), output = Pipe()
    var registered: NSRunningApplication?
    init() throws {
        let bundled = Bundle.main.url(forResource: "fixture", withExtension: "py")
        let script = bundled ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fixture.py")
        guard FileManager.default.fileExists(atPath: script.path) else { throw Failure("missing fixture") }
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-I", "-B", script.path]
        proc.standardInput = input
        proc.standardOutput = output
        try proc.run()
    }
    func stop() {
        try? input.fileHandleForWriting.close()
        proc.waitUntilExit()
    }
    func request(_ command: String = "snapshot", tick: () -> Void = {}) throws -> Sample {
        guard proc.isRunning else { throw Failure("fixture closed") }
        try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        let deadline = Date().addingTimeInterval(15)
        let reader = output.fileHandleForReading
        var message = Data()
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            tick()
            if poll(&descriptor, 1, 0) > 0 {
                let chunk = reader.availableData
                if chunk.isEmpty { throw Failure("fixture ended") }
                message.append(chunk)
                if message.last == 10 { break }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
        }
        guard let sample = try? JSONDecoder().decode(Sample.self, from: message) else {
            throw Failure("bad fixture response for " + command)
        }
        guard sample.pid > 1, let target = NSRunningApplication(processIdentifier: sample.pid),
              target.bundleIdentifier == "com.google.Chrome", !target.isTerminated,
              registered == nil || registered == target else { throw Failure("unexpected process") }
        registered = target
        return sample
    }
}

final class Shield: NSWindow {
    override var canBecomeKey: Bool { true }
    var events = 0
    var lostKey = 0
    override func resignKey() { lostKey += 1; super.resignKey() }
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .keyDown, .keyUp: events += 1
        default: break
        }
        super.sendEvent(event)
    }
}

enum Mode: String {
    case pid, numbered, relative, commandRelative, webControl
}

@MainActor
final class Trial {
    let fixture: Fixture
    let shield: Shield
    let deskHeight: CGFloat
    let point = CGPoint(x: 413, y: 426)
    var aID = 0, bID = 0
    var frontChanged = false, stackChanged = false, samples = 0
    var activation: NSObjectProtocol?
    var expected: Int32 = 0
    var busy = false
    var prior: NSRunningApplication?
    var reports: [Report] = []
    var native = CGPreflightPostEventAccess() && !CommandLine.arguments.contains("--control-only")

    init() throws {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow"
        else { throw Failure("locked session") }
        guard let screen = NSScreen.screens.first, screen.frame.width >= 920, screen.frame.height >= 720 else {
            throw Failure("display too small")
        }
        prior = NSWorkspace.shared.frontmostApplication
        deskHeight = screen.frame.height
        let frame = CGRect(x: 76, y: deskHeight-645, width: 750, height: 555)
        shield = Shield(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        shield.isReleasedWhenClosed = false
        shield.isOpaque = true
        shield.backgroundColor = .windowBackgroundColor
        let label = NSTextField(labelWithString: "Paneport  ·  Background input test")
        label.font = .systemFont(ofSize: 22, weight: .semibold)
        label.sizeToFit()
        label.setFrameOrigin(CGPoint(x: 190, y: 264))
        shield.contentView?.addSubview(label)
        fixture = try Fixture()
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] info in
            let pid = (info.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.busy else { return }
                if pid != self.expected { self.frontChanged = true }
            }
        }
    }

    func finish() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        let restore = NSApp.isActive || fixture.registered?.isActive == true
        shield.orderOut(nil)
        fixture.stop()
        if restore, let prior, !prior.isTerminated { prior.activate(options: []) }
    }

    struct Surface {
        let id: Int, pid: Int32, rect: CGRect
    }
    func stack() -> [Surface] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]
        return (list ?? []).compactMap { row in
            guard let pid = row["kCGWindowOwnerPID"] as? Int32,
                  pid == fixture.registered?.processIdentifier || pid == getpid(),
                  row["kCGWindowLayer"] as? Int == 0,
                  let number = row["kCGWindowNumber"] as? Int,
                  let r = row["kCGWindowBounds"] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: r) else { return nil }
            return Surface(id: number, pid: pid, rect: rect)
        }
    }
    func bind(_ sample: Sample) throws {
        func resolve(_ name: String) throws -> Int {
            let matches = stack().filter { $0.pid == sample.pid && $0.rect == sample.pages[name]?.bounds.rect }
            guard matches.count == 1, matches[0].rect.contains(point) else { throw Failure("cannot bind \(name) matches=\(matches.count) size=\(String(describing: sample.pages[name]?.bounds.rect))") }
            return matches[0].id
        }
        let id = try resolve("A")
        guard aID == 0 || id == aID else { throw Failure("A changed") }
        aID = id
        bID = sample.pages["B"] == nil ? 0 : try resolve("B")
    }

    // AppKit mouse-down hit testing uses the opposite vertical axis from CG.
    func orderOK(_ cover: Int) -> Bool {
        let rows = stack()
        guard let a = rows.firstIndex(where: { $0.id == aID }),
              let top = rows.firstIndex(where: { $0.id == cover }),
              rows[a].pid == fixture.registered?.processIdentifier,
              rows[top].rect.contains(rows[a].rect), top <= a else { return false }
        if bID != 0, let b = rows.firstIndex(where: { $0.id == bID }) {
            guard top <= b && b < a else { return false }
        } else if bID != 0 { return false }
        let hit = NSWindow.windowNumber(at: CGPoint(x: point.x, y: deskHeight - point.y),
                                        belowWindowWithWindowNumber: 0)
        return hit == cover
    }
    func monitor(_ cover: Int) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != expected { frontChanged = true }
        if !orderOK(cover) { stackChanged = true }
        samples += 1
    }
    func settle(_ seconds: Double, cover: Int? = nil) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if let cover { monitor(cover) }
            while let event = NSApp.nextEvent(matching: .any, until: .distantPast,
                                                 inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.006))
        } while Date() < end
    }

    func post(_ mode: Mode, _ sample: Sample, mouse: Bool) throws {
        guard native, CGPreflightPostEventAccess(), let app = fixture.registered, !app.isTerminated,
              app.processIdentifier == sample.pid, let rect = sample.pages["A"]?.bounds.rect,
              stack().contains(where: { $0.id == aID && $0.pid == sample.pid && $0.rect == rect })
        else { throw Failure("target not verified") }
        let local = CGPoint(x: point.x - rect.minX, y: rect.maxY - point.y)
        var pair: [CGEvent] = []
        for down in [true, false] {
            let event: CGEvent?
            if mouse {
                // For an external NSWindow, the receiving AppKit process interprets
                // the numbered event's coordinates relative to the top left of the window.
                let base = CGPoint(x: local.x, y: deskHeight - (point.y - rect.minY))
                event = NSEvent.mouseEvent(with: down ? .leftMouseDown : .leftMouseUp,
                    location: base, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: aID, context: nil, eventNumber: 1, clickCount: 1,
                    pressure: down ? 1 : 0)?.cgEvent
            } else if mode == .numbered {
                event = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: local,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: aID, context: nil, characters: "7", charactersIgnoringModifiers: "7",
                    isARepeat: false, keyCode: 26)?.cgEvent
            } else {
                event = CGEvent(keyboardEventSource: nil, virtualKey: 26, keyDown: down)
            }
            guard let event else { throw Failure("could not build event pair") }
            event.flags = mouse && mode == .commandRelative ? .maskCommand : []
            pair.append(event)
        }
        pair[0].postToPid(sample.pid)
        settle(0.04, cover: shield.isKeyWindow ? shield.windowNumber : bID != 0 ? bID : aID)
        guard !app.isTerminated else { throw Failure("browser exited") }
        pair[1].postToPid(sample.pid)
    }

    // Read only the isolated browser's focused-window identity. Never read
    // the system-wide focused element, title or text.
    func browserFocus(_ pid: Int32) -> CFTypeRef? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success
        else { return nil }
        return value
    }

    func test(_ scene: String, cover: Int, mode: Mode, kind: String) throws {
        if scene == "external-two" && kind == "both" && mode != .webControl {
            guard NSApp.isActive || fixture.registered?.isActive == true else { throw Failure("interrupted") }
            _ = try fixture.request("resetB")
            try restoreShield()
        }
        var first = try fixture.request()
        if cover == shield.windowNumber, first.pages.values.contains(where: { $0.state.focused }) || !shield.isKeyWindow || !orderOK(cover) {
            try restoreShield()
            first = try fixture.request()
        }
        if bID != 0 && cover == bID && (first.pages["B"]?.state.focused != true ||
                first.pages["A"]?.state.focused == true || !orderOK(cover)) {
            _ = try fixture.request("resetB")
            settle(0.18)
            first = try fixture.request()
        }
        try bind(first)
        let foreign = cover == shield.windowNumber
        expected = foreign ? getpid() : first.pid
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == expected, orderOK(cover),
              !foreign || shield.isKeyWindow, first.pages["A"]?.state.field == true,
              first.pages["A"]?.state.focused == (cover == aID),
              first.pages["B"]?.state.focused == (bID == 0 ? nil : cover == bID)
        else {
            let flags = [NSWorkspace.shared.frontmostApplication?.processIdentifier == expected, orderOK(cover),
                         shield.isKeyWindow, first.pages["A"]?.state.field == true,
                         first.pages["A"]?.state.focused == true, first.pages["B"]?.state.focused == true]
            throw Failure("unstable baseline \(scene) \(mode.rawValue) \(kind) front/stack/key/field/a/b \(flags)")
        }
        let previousFocus = browserFocus(first.pid)
        let keyLoss = shield.lostKey, intercepted = shield.events
        samples = 0
        frontChanged = false
        stackChanged = false
        busy = true
        defer { busy = false }
        monitor(cover)
        guard !frontChanged && !stackChanged else { throw Failure("target moved before test") }
        if mode == .webControl {
            _ = try fixture.request("webControl") { self.monitor(cover) }
        } else {
            try post(mode, first, mouse: kind != "key")
            if kind == "both" {
                settle(0.09, cover: cover)
                guard !frontChanged && !stackChanged else { throw Failure("unstable before key") }
                try post(.numbered, first, mouse: false)
            }
        }
        settle(0.20, cover: cover)
        let last = try fixture.request { self.monitor(cover) }
        monitor(cover)
        guard Set(first.pages.keys) == Set(last.pages.keys) else { throw Failure("page set changed") }
        var changes: [String: [String: Int]] = [:]
        for (name, page) in first.pages {
            guard let after = last.pages[name], page.bounds.rect == after.bounds.rect else {
                throw Failure("window changed during test")
            }
            changes[name] = after.state.diff(page.state)
        }
        let lost = shield.lostKey != keyLoss || (foreign && !shield.isKeyWindow)
        var internalFocus = "unknown"
        if let previousFocus, let current = browserFocus(first.pid) {
            internalFocus = CFEqual(previousFocus, current) ? "stable" : "changed"
        }
        reports.append(["browserFocus": internalFocus, "scene": scene, "mode": mode.rawValue, "kind": kind, "changes": changes,
                        "frontChanged": frontChanged, "stackChanged": stackChanged,
                        "shieldLostKey": lost, "shieldEvents": shield.events - intercepted, "samples": samples])
        if (frontChanged || lost || (stackChanged && cover != bID)) && fixture.registered?.isActive != true && !NSApp.isActive {
            throw Failure("foreground or stacking changed during test")
        }
    }

    func restoreShield() throws {
        guard let app = fixture.registered, !app.isTerminated, NSApp.isActive || app.isActive else {
            throw Failure("fixture lost foreground")
        }
        app.activate(options: [])
        settle(0.15)
        shield.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settle(0.2)
    }

    func stage(_ scene: String, shielded: Bool, two: Bool) throws {
        if shielded {
            shield.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        settle(0.40)
        let start = try fixture.request()
        try bind(start)
        let cover = shielded ? shield.windowNumber : two ? bID : aID
        if native {
            for mode in [Mode.pid, .numbered, .relative, .commandRelative] {
                let kinds = mode == .pid || mode == .numbered ? ["key"] : ["mouse"]
                for kind in kinds {
                    try test(scene, cover: cover, mode: mode, kind: kind)
                }
            }
        }
        if native {
            for _ in 0..<(CommandLine.arguments.contains("--repeat") ? 3 : 1) {
                try test(scene, cover: cover, mode: .relative, kind: "both")
                try test(scene, cover: cover, mode: .commandRelative, kind: "both")
            }
        }
        try test(scene, cover: cover, mode: .webControl, kind: "both")
    }
    func run() throws {
        _ = try fixture.request("A")
        try stage("uncovered", shielded: false, two: false)
        _ = try fixture.request("B")
        try stage("same-process", shielded: false, two: true)
        _ = try fixture.request("resetB")
        settle(0.12)
        try stage("external-two", shielded: true, two: true)
        try restoreShield()
        _ = try fixture.request("dropB")
        try stage("external-one", shielded: true, two: false)
    }
}

#if !HYBRID_TRIAL
@main @MainActor struct Run {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let bundled = Bundle.main.bundleIdentifier == "io.paneport.inputtrial"
        var result: Report = ["native": CGPreflightPostEventAccess(), "ax": AXIsProcessTrusted()]
        let cli = CommandLine.arguments
        if cli.contains("--request") && bundled {
            if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
        } else if !cli.contains("--check") {
            do {
                let trial = try Trial()
                defer { trial.finish(); result["trials"] = trial.reports }
                try trial.run()
                result["finished"] = true
            } catch { result["failure"] = String(describing: error) }
        }
        let data = try! JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
        if bundled {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("io.paneport.inputtrial.json")
            try! data.write(to: url, options: .atomic)
        } else {
            FileHandle.standardOutput.write(data + Data([10]))
        }
        if result["failure"] != nil { exit(1) }
    }
}
#endif
