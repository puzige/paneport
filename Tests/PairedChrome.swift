import Foundation
import CoreGraphics
import ImageIO

// Only this test target substitutes the capture function. The real app links
// Host.m, which also checks macOS authorization at the moment of capture.
func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    precondition(String(cString: bundle) == (mode < 3 ? "com.google.Chrome" : "com.apple.TextEdit"))
    guard (mode == 2 ? number == 121 : (101...102).contains(number)), pid == 17 else { return }
    let out = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    if mode == 1 {
        // More than a single socket buffer, with a short tail before EOF.
        try? out.write(contentsOf: Data(repeating: UInt8(number), count: 1_048_579))
        return
    }
    let bitmap = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, bitmap.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
    try? out.write(contentsOf: data as Data)
}

// The integration target never links the native event sender. Verify exactly
// what reached its boundary after pairing, serialization and host routing.
@MainActor final class DirectInput {
    static var received = [HostInputRequest]()
    private var clicked: String?
    var hoverCursor: String? { "hand" }
    func reset() { clicked = nil }
    func send(_ request: HostInputRequest, to state: RemoteWindow) -> String? {
        precondition(request.id == state.id && request.number == state.number && request.box == state.box)
        precondition(state.pid == 17 && state.active == false && state.popups?.isEmpty == true)
        Self.received.append(request)
        switch request.action {
        case .click: clicked = state.id
        case .hover(x: 0, y: 0): return "blocked"
        case .key, .text: precondition(clicked == state.id)
        default: break
        }
        return nil
    }
}

@main @MainActor struct Integration {
    static func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready() {
            precondition(ContinuousClock.now < deadline, "Device connection timed out")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func request(_ browser: Chrome, _ command: [String: Any]) async throws -> ChromeReply {
        var reply: ChromeReply?
        browser.send(command) { reply = $0 }
        try await wait { reply != nil }
        return reply!
    }

    static func main() async throws {
        try WindowInventory.testInventory()
        signal(SIGPIPE, SIG_IGN)
        UserDefaults.standard.register(defaults: ["directInputEnabled":false])
        DispatchQueue.global().asyncAfter(deadline:.now()+35) {
            print("Paired Chrome integration timed out")
            exit(1)
        }
        let names = (0..<2).map { _ in "paired-chrome." + UUID().uuidString }
        let stores = names.map { UserDefaults(suiteName: $0)! }
        defer { for i in 0..<2 { stores[i].removePersistentDomain(forName: names[i]) } }
        var allowed = false
        let server = DeviceCenter(defaults: stores[0], identity: try .ephemeral(), port: .any,
                                  announce: false, captureAuthorized: { allowed },
                                  host: HostService(makeController: { NativeWindows(discovery: { WindowInventory.mockChrome }) }))
        server.setSharing(true)
        defer { server.stop() }
        try await wait { server.sharing }
        let client = DeviceCenter(defaults: stores[1], identity: try .ephemeral(),
                                  port: server.listeningPort!, announce: false)
        defer { client.stop() }
        client.pair(address: "127.0.0.1")
        try await wait { server.pairing != nil && client.pairing != nil }
        precondition(server.pairing?.code == client.pairing?.code)
        server.confirm()
        client.confirm()
        try await wait { !client.devices.isEmpty }
        let mac = client.devices[0]
        do {
            _ = try await client.resolve(mac)
            preconditionFailure("Missing screen capture authorization was ignored")
        } catch PeerFailure.permission {}
        allowed = true
        let target = try await client.resolve(mac)
        precondition(target.peerID == mac.id)
        let picker = Chrome(endpoint: target, center: client)
        try picker.start()
        let catalog = try await request(picker, ["op":"list"])
        precondition(catalog.items?.count == 2 && catalog.directInput == nil)
        picker.stop()
        let preview = try client.open(target, kind: "frame", number: 101, pid: 17)
        let ok = await Task.detached {
            let image = Thumbnails.read(target, number: 101, pid: 17, direct: preview)
            return image?.width == 40 && image?.height == 30
        }.value
        precondition(ok, "Preview did not survive closing the list channel")
        let full = try client.open(target, kind:"frame", number:101, pid:17)
        let fullOK = await Task.detached {
            let image = Thumbnails.original(full)
            return image?.width == 40 && image?.height == 30
        }.value
        precondition(fullOK, "Paired full-resolution preview must not require a desktop login")
        let browser = Chrome(endpoint: target, center: client)
        defer { browser.stop() }
        try browser.start()
        _ = try await request(browser, ["op":"list"])
        let selected = try await request(browser, ["op":"select", "ids":["1","2"], "width":1280, "height":800])
        precondition(selected.states?.count == 2)
        let popup = selected.states![0].popups![0]
        let frame = try client.open(target, kind:"frame", number:popup.number, pid:17)
        let popupOK = await Task.detached {
            defer { frame.close() }
            let decoded = try? PopupImage.read(frame.read, for: popup)
            return decoded?.image.width == 2 * popup.box.width && decoded?.image.height == 2 * popup.box.height &&
                decoded?.accepts(CGPoint(x: 2, y: 3)) == true
        }.value
        precondition(popupOK, "A popup must traverse the frame channel at native resolution")
        let streams = try [UInt32(101),102].map { try client.open(target, kind:"stream", number:$0, pid:17) }
        let matches = try await Task.detached {
            for (i, channel) in streams.enumerated() {
                defer { channel.close() }
                let data = try channel.read.readToEnd()
                guard data == Data(repeating: UInt8(101+i), count:1_048_579) else { return false }
            }
            return true
        }.value
        precondition(matches)

        // Exercise both fully covered synthetic windows through the paired channel.
        UserDefaults.standard.register(defaults: ["directInputEnabled":true])
        let directCatalog = try await request(browser, ["op":"list"])
        precondition(directCatalog.directInput == true && directCatalog.hover == nil)
        let direct = try await request(browser, ["op":"select", "ids":["1","2"], "width":1280,
                                                 "height":800, "directInput":true])
        precondition(direct.directInput == true && direct.hover == true && direct.states?.first?.active == false)
        let steps: [([String:Any], HostInputRequest.Action)] = [
            (["kind":"click", "x":210, "y":236, "button":0, "count":1, "mods":0],
             .click(x:210, y:236, button:0, count:1, mods:0)),
            (["kind":"hover", "x":205, "y":96], .hover(x:205, y:96)),
            (["kind":"hover", "x":0, "y":0], .hover(x:0, y:0)),
            (["kind":"key", "code":37, "mods":8], .key(code:37, mods:8)),
            (["kind":"key", "code":0, "mods":8], .key(code:0, mods:8)),
            (["kind":"text", "text":"中文验证"], .text("中文验证"))
        ]
        for state in direct.states! {
            for (var command, expected) in steps {
                // Session normally polls while inputs are in flight. A serial test
                // cannot assume twelve round trips fit one 600 ms window snapshot.
                let snapshot = try await request(browser, ["op":"poll"])
                precondition(snapshot.error == nil && snapshot.directInput == nil && snapshot.hover == nil)
                precondition(snapshot.states?.map(\.id) == direct.states?.map(\.id))
                precondition(snapshot.states?.map(\.number) == direct.states?.map(\.number))
                let before = DirectInput.received.count
                command["op"] = "input"
                command["id"] = state.id
                command["number"] = state.number
                command["box"] = ["x":40,"y":40,"width":800,"height":600]
                let reply = try await request(browser, command)
                let last = DirectInput.received.last
                precondition(DirectInput.received.count == before + 1 &&
                             last?.id == state.id && last?.action == expected,
                             "Unexpected delivery at step \(before + 1), error=\(reply.error ?? "none")")
                if expected == .hover(x:0, y:0) {
                    precondition(reply.error == "blocked" && reply.done == nil && reply.cursor == nil)
                } else {
                    precondition(reply.done == true && reply.error == nil)
                    precondition(reply.cursor == (expected == .hover(x:205, y:96) ? "hand" : nil))
                }
            }
        }
        precondition(DirectInput.received.count == 2 * steps.count)
        UserDefaults.standard.register(defaults: ["directInputEnabled":false])
        server.revokeBackgroundInput()
        precondition(!UserDefaults.standard.bool(forKey:"directInputEnabled"))
        let denied = try await request(browser, ["op":"input", "id":"1", "number":101,
                                                "box":["x":40,"y":40,"width":800,"height":600],
                                                "kind":"key", "code":36, "mods":0])
        precondition(denied.error == "unavailable" && denied.done == nil)
        let deniedHover = try await request(browser, ["op":"input", "id":"1", "number":101,
                                                      "box":["x":40,"y":40,"width":800,"height":600],
                                                      "kind":"hover", "x":205, "y":96])
        precondition(deniedHover.error == "unavailable" && deniedHover.done == nil && deniedHover.cursor == nil)
        precondition(DirectInput.received.count == 2 * steps.count)
        let poll = try await request(browser, ["op":"poll"])
        precondition(poll.states?.count == 2 && poll.directInput == nil && poll.hover == nil && poll.cursor == nil)
        var ended = false
        browser.onEnd = { ended = true }
        server.setSharing(false)
        try await wait { ended }
        print("Paired Chrome: permission notice, catalog, PNG, popup, two binary streams, paired per-window clicks, hover, shortcuts, Chinese commits, input opt-out and shutdown passed")
    }
}
