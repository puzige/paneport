import Foundation
import CoreGraphics
import ImageIO

// Only this test target substitutes the capture function. The real app links
// Host.m, which also checks macOS authorization at the moment of capture.
func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ video: Int32) {
    guard (101...102).contains(number), pid == 17 else { return }
    let out = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    if video != 0 {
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
        signal(SIGPIPE, SIG_IGN)
        DispatchQueue.global().asyncAfter(deadline:.now()+35) {
            print("Paired Chrome integration timed out")
            exit(1)
        }
        let names = (0..<2).map { _ in "paired-chrome." + UUID().uuidString }
        let stores = names.map { UserDefaults(suiteName: $0)! }
        defer { for i in 0..<2 { stores[i].removePersistentDomain(forName: names[i]) } }
        var allowed = false
        let server = DeviceCenter(defaults: stores[0], identity: try .ephemeral(), port: .any,
                                  announce: false, captureAuthorized: { allowed })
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
        precondition(catalog.items?.count == 2)
        picker.stop()
        let preview = try client.open(target, kind: "frame", number: 101, pid: 17)
        let ok = await Task.detached {
            let image = Thumbnails.read(target, number: 101, pid: 17, direct: preview)
            return image?.width == 40 && image?.height == 30
        }.value
        precondition(ok, "Preview did not survive closing the list channel")
        let browser = Chrome(endpoint: target, center: client)
        defer { browser.stop() }
        try browser.start()
        _ = try await request(browser, ["op":"list"])
        let selected = try await request(browser, ["op":"select", "ids":["1","2"], "width":1280, "height":800])
        precondition(selected.states?.count == 2)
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
        var ended = false
        browser.onEnd = { ended = true }
        server.setSharing(false)
        try await wait { ended }
        print("Paired Chrome: permission notice, catalog, PNG, two binary streams and shutdown passed")
    }
}
