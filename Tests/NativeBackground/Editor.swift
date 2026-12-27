import AppKit

func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    preconditionFailure("Unexpected capture")
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main @MainActor private struct Editor {
    static func main() {
        do { try check() }
        catch {
            print("Editor test failed: \(error)")
            exit(1)
        }
    }

    static func check() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard DirectInput.authorized else { throw Failure("Requires Accessibility and event posting access") }
        guard CommandLine.arguments.count == 2, let front = NSWorkspace.shared.frontmostApplication,
              let executable = Bundle.main.executableURL else { throw Failure("No foreground session") }
        let id = CommandLine.arguments[1]
        let path = executable.deletingLastPathComponent().appendingPathComponent("Fixture.app")
        guard id.hasPrefix("org.example.native-editor."), let bundle = Bundle(url: path),
              bundle.bundleIdentifier == id, let fixture = bundle.executableURL else { throw Failure("Missing fixture") }

        signal(SIGPIPE, SIG_IGN)
        let query = Pipe(), replies = Pipe(), child = Process()
        child.executableURL = fixture
        child.standardInput = query
        child.standardOutput = replies
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        func receive() throws -> String {
            let data = replies.fileHandleForReading.availableData
            guard !data.isEmpty else {
                child.waitUntilExit()
                throw Failure("Fixture exited with status \(child.terminationStatus) (6 activation, 7 raw input, 8 timeout)")
            }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        let pid = child.processIdentifier
        let ready = try receive().split(separator: " ")
        guard ready.count == 3, ready[0] == "ready", Int32(ready[1]) == pid, pid > 1,
              front.processIdentifier != pid, let number = UInt32(ready[2]), number > 0,
              let instance = WindowInventory.instance(pid: pid),
              let target = NSRunningApplication(processIdentifier: pid), target.bundleIdentifier == id,
              target.executableURL?.resolvingSymlinksInPath() == fixture.resolvingSymlinksInPath(),
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              rows.count == 1, rows[0]["kCGWindowOwnerPID"] as? Int32 == pid,
              rows[0]["kCGWindowNumber"] as? UInt32 == number,
              let bounds = rows[0]["kCGWindowBounds"] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds), rect == rect.integral
        else { throw Failure("Invalid fixture identity or geometry") }
        let box = RemoteBox(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
        let state = RemoteWindow(id: NativeWindows.identifier(pid, number), box: box, clear: false, focus: false,
                                 active: false, keyboard: false, popups: [], blocked: [], number: number, pid: pid,
                                 bundleID: id, instance: instance, nativeInput: true)
        var input = DirectInput()
        defer { input.reset() }

        func validate() throws {
            guard child.isRunning, !target.isTerminated, !target.isActive, target.bundleIdentifier == id,
                  WindowInventory.instance(pid: pid) == instance, NSWorkspace.shared.frontmostApplication == front
            else { throw Failure("Fixture or foreground changed") }
        }
        func expect(_ expected: String, changeSelection: Bool = false) throws {
            try query.fileHandleForWriting.write(contentsOf: Data([changeSelection ? 2 : 1]))
            let value = try receive()
            guard value == expected else { throw Failure("Expected \(expected), observed \(value)") }
            try validate()
        }
        func send(_ fields: [String: Any], expecting expected: String, refusal: String? = nil) throws {
            var command = fields
            command["op"] = "input"
            command["id"] = state.id
            command["number"] = number
            command["box"] = ["x": box.x, "y": box.y, "width": box.width, "height": box.height]
            let request = try HostInputRequest(command, for: state)
            try validate()
            let reason = input.send(request, to: state)
            guard reason == refusal else {
                throw Failure("Unexpected input decision before \(expected): \(reason ?? "accepted")")
            }
            for _ in 0..<5 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                try validate()
            }
            try expect(expected)
        }
        try expect("empty")
        // A test target may be covered by another editable control. A
        // different resolved field must not be touched, even within this PID.
        let otherElement = AXUIElementCreateApplication(pid)
        input = DirectInput(editorConstraint: { CFEqual($0, otherElement) })
        let click: [String:Any] = ["kind":"click", "x":102, "y":91, "button":0, "count":1, "mods":0]
        try send(click, expecting:"empty", refusal:"unsupported")
        try send(["kind":"text", "text":"取消"], expecting:"empty", refusal:"focus")
        var approved: AXUIElement?
        input = DirectInput(editorConstraint: { element in
            if let approved { return CFEqual(approved, element) }
            approved = element
            return true
        })
        try send(click, expecting:"empty")
        approved = otherElement
        try send(["kind":"text", "text":"取消"], expecting:"empty", refusal:"focus")
        input.reset()
        input = DirectInput()
        try send(click, expecting:"empty")
        try send(["kind":"text", "text":"中文测试"], expecting:"inserted")
        // The initial empty-field click cannot demonstrate caret movement.
        // Verify the next hit moves it from the end back to the first glyph.
        try send(["kind":"click", "x":6, "y":34, "button":0, "count":1, "mods":0], expecting:"moved")
        try send(["kind":"key", "code":0, "mods":8], expecting:"selected")
        try send(["kind":"key", "code":51, "mods":0], expecting:"empty")
        try send(["kind":"text", "text":"中文测试"], expecting:"inserted")
        try send(["kind":"key", "code":0, "mods":8], expecting:"selected")
        try expect("moved", changeSelection:true)
        try send(["kind":"text", "text":"取消"], expecting:"moved", refusal:"focus")
        try send(["kind":"key", "code":0, "mods":8], expecting:"moved", refusal:"focus")
        try query.fileHandleForWriting.close()
        child.waitUntilExit()
        guard child.terminationStatus == 0, NSWorkspace.shared.frontmostApplication == front else {
            throw Failure("Fixture did not exit cleanly or foreground changed")
        }
        print("Background NSTextView: caret, Chinese text, select all, deletion and changed selection refusal passed without activation or raw input.")
    }
}
