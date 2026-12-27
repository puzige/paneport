import AppKit

// HostService links against this symbol. This test never captures a screen.
func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    preconditionFailure("Unexpected capture")
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main @MainActor private struct Overlap {
    static func main() {
        do { try check() }
        catch {
            print("Overlap test failed: \(error)")
            exit(1)
        }
    }

    // Require exactly two visible window surfaces belonging to this child.
    // Keep their z order so that involuntary foregrounding also fails the test.
    static func surfaces(_ pid: Int32) throws -> [(UInt32, CGRect)] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] else { throw Failure("Cannot inspect fixture geometry") }
        return rows.compactMap { row in
            guard row["kCGWindowOwnerPID"] as? Int32 == pid, row["kCGWindowLayer"] as? Int == 0,
                  let id = row["kCGWindowNumber"] as? UInt32,
                  let bounds = row["kCGWindowBounds"] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (id, rect)
        }
    }

    static func check() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard DirectInput.authorized else { throw Failure("Requires Accessibility and event posting access") }
        guard CommandLine.arguments.count == 2,
              let front = NSWorkspace.shared.frontmostApplication,
              let executable = Bundle.main.executableURL else { throw Failure("No foreground session") }
        let bundleID = CommandLine.arguments[1]
        let path = executable.deletingLastPathComponent().appendingPathComponent("Fixture.app")
        guard bundleID.hasPrefix("org.example.native-overlap."),
              let bundle = Bundle(url: path), bundle.bundleIdentifier == bundleID,
              let fixture = bundle.executableURL else { throw Failure("Missing temporary fixture") }

        let pipe = Pipe(), child = Process()
        child.executableURL = fixture
        child.standardOutput = pipe
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let pid = child.processIdentifier
        let output = pipe.fileHandleForReading
        let ready = String(decoding: output.availableData, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard !ready.contains("activated") else { throw Failure("Fixture activated at startup, no input sent") }
        guard ready.count == 4, ready[0] == "ready", Int32(ready[1]) == pid, pid > 1,
              front.processIdentifier != pid, let token = WindowInventory.instance(pid: pid)
        else { throw Failure("Invalid fixture handshake, no input sent") }
        // The fixture may be ready before Launch Services publishes its bundle.
        for _ in 0..<20 {
            if let target = NSRunningApplication(processIdentifier: pid),
               target.bundleIdentifier != nil, target.executableURL != nil { break }
            guard child.isRunning, NSWorkspace.shared.frontmostApplication == front
                else { throw Failure("Fixture exited or foreground changed during startup") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard let target = NSRunningApplication(processIdentifier: pid), target.bundleIdentifier == bundleID,
              target.executableURL?.resolvingSymlinksInPath() == fixture.resolvingSymlinksInPath()
        else { throw Failure("Could not verify fixture bundle and executable, no input sent") }
        let ids = ready.dropFirst(2).compactMap { UInt32($0) }
        let rows = try surfaces(pid)
        guard Set(ids).count == 2, !ids.contains(0), rows.count == 2, Set(rows.map(\.0)) == Set(ids),
              rows[0].1 == rows[1].1, rows[0].1 == rows[0].1.integral
        else { throw Failure("Expected two fully overlapping windows") }
        let rect = rows[0].1
        let box = RemoteBox(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
        // Limit discovery to the fixture. Exercise real AX binding and every
        // control transition, including selection with a smaller viewport.
        let native = NativeWindows(discovery: {
            ids.map { WindowInventory.Record(pid: pid, number: $0, bundle: bundleID, frame: rect, title: "Test") }
        })
        defer { native.release() }
        var scope = HostScope()
        func control(_ command: [String: Any]) throws -> ChromeReply {
            let line = try JSONSerialization.data(withJSONObject: command)
            guard case .controller(let action) = try scope.request(line, nativeInputEnabled: true) else {
                throw Failure("Unexpected route")
            }
            let reply = try native.process(action) { _ in throw Failure("Unexpected browser command") }
            let decoded = try JSONDecoder().decode(ChromeReply.self, from: reply)
            try scope.receive(action, reply: decoded)
            return decoded
        }
        let list = try control(["op":"list"])
        let names = ids.map { NativeWindows.identifier(pid, $0) }
        guard let items = list.items, items.map(\.id) == names,
              items.allSatisfy({ $0.viewOnly != true && $0.instance == token && $0.bundleID == bundleID })
        else { throw Failure("Missing exact AX window binding") }
        let selection = try control(["op":"select","ids":names,"width":540,"height":340,"nativeInput":true])
        guard let states = selection.states, states.map(\.number) == ids,
              states.allSatisfy({ $0.nativeInput == true && $0.box == box && $0.pid == pid })
        else { throw Failure("Selection changed the original windows") }
        let input = DirectInput()
        defer { input.reset() }

        func validate() throws {
            guard child.isRunning, !target.isTerminated, !target.isActive, target.bundleIdentifier == bundleID,
                  WindowInventory.instance(pid: pid) == token, NSWorkspace.shared.frontmostApplication == front,
                  try surfaces(pid).elementsEqual(rows, by: { $0.0 == $1.0 && $0.1 == $1.1 }) else {
                throw Failure("Fixture identity, focus, stacking order or geometry changed")
            }
        }
        func request(_ state: RemoteWindow, _ command: [String: Any]) throws -> HostInputRequest {
            var fields = command
            fields["op"] = "input"
            fields["id"] = state.id
            fields["number"] = command["number"] ?? state.number
            fields["box"] = ["x": box.x, "y": box.y, "width": box.width, "height": box.height]
            guard case .input(let input, let target) = try scope.request(
                JSONSerialization.data(withJSONObject: fields), nativeInputEnabled: true
            ), target.number == state.number else { throw Failure("Unexpected input recipient") }
            return input
        }

        try validate()
        let key: [String: Any] = ["kind":"key", "code":0, "mods":0]
        do {
            _ = try request(states[0], ["kind":"key", "code":0, "mods":0, "number":ids[1]])
            throw Failure("Accepted a forged window number")
        } catch HostInputRequest.Rejection.stale {}
        let early = try request(states[0], key)
        guard input.send(early, to: states[1]) == "stale",
              input.send(early, to: states[0]) == "focus" else {
            throw Failure("Failed to reject a mismatched recipient or typing before a click")
        }

        let expired = try HostInputRequest([
            "op":"input", "id":names[0], "number":ids[0], "kind":"scroll",
            "box":["x":box.x,"y":box.y,"width":box.width,"height":box.height],
            "x":145, "y":100, "dx":0, "dy":-42
        ], for:states[0], deadline:ProcessInfo.processInfo.systemUptime - 1)
        guard input.send(expired, to:states[0]) == "stale" else {
            throw Failure("Expired input reached the fixture")
        }

        var expected = [String]()
        for (step, index) in [1, 0, 1, 0, 1, 0, 1, 0].enumerated() {
            _ = try control(["op":"poll"])
            let state = states[index], x = 145 + 7 * step, y = 100 + 5 * step
            let destination = "\(state.number) \(x) \(y)"
            let action: HostInputRequest
            if step % 4 < 2 {
                let dx = index == 1 ? 0 : -24, dy = index == 1 ? -37 : 42
                action = try request(state, ["kind":"scroll", "x":x, "y":y, "dx":dx, "dy":dy])
                expected.append("wheel \(destination) \(dx) \(dy)")
            } else {
                action = try request(state, ["kind":"click", "x":x, "y":y, "button":0, "count":1, "mods":0])
            }
            try validate()
            // An opaque custom view cannot prove an editable target. A numbered
            // click might activate the app. It must never be sent as a fallback.
            let error = input.send(action, to: state)
            guard error == (step % 4 < 2 ? nil : "unsupported") else {
                throw Failure("Unexpected input decision at step \(step + 1)")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            try validate()
        }
        let remaining = try control(["op":"drop","id":names[0]])
        guard remaining.states?.map(\.number) == [ids[1]] else { throw Failure("Wrong remaining target") }
        try validate()
        _ = try control(["op":"release"])
        try validate()
        child.terminate()
        child.waitUntilExit()
        let receipts = String(decoding: output.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        guard receipts == expected, NSWorkspace.shared.frontmostApplication == front else {
            let mismatch = zip(receipts, expected).prefix { $0 == $1 }.count
            throw Failure("Unexpected delivery at receipt \(mismatch + 1) (\(receipts.count)/\(expected.count))")
        }
        print("Fully overlapping native windows: four scrolls delivered, four opaque clicks denied. Foreground, z order and input guards passed.")
    }
}
