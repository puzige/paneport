import Cocoa

// No VNC framework, network, child processes or real windows in this test.
struct VNCConfiguration {
    enum Sizing { case matchClient }
    enum System { case mac }
    struct Policy { let isEnabled: Bool }
    let enableHighPerformanceMode: Bool
    let displaySizingMode: Sizing
    let enableRemoteAudio: Bool
    let remoteSystem: System
    let reconnectionPolicy: Policy
    var fixedVirtualDisplayPointSize: CGSize?
}

struct VNCCredentials {
    init(host: String, password: String, username: String) {}
}

@MainActor final class VNCSession {
    static weak var current: VNCSession?
    static var logins = 0, disconnects = 0
    struct State { var isConnected = false }
    struct Renderer { var latestComposedFrame: CVPixelBuffer? }
    var videoBandRenderer = Renderer()
    var connectionState = State()
    let isHighPerformanceMode: Bool

    init(configuration: VNCConfiguration) {
        isHighPerformanceMode = configuration.enableHighPerformanceMode
        Self.current = self
    }

    func connect(credentials: VNCCredentials) async throws {
        Self.logins += 1
        connectionState.isConnected = true
    }

    func deliverFrame() {
        var frame: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_32BGRA,
                                         nil, &frame) == kCVReturnSuccess)
        videoBandRenderer.latestComposedFrame = frame
    }

    func disconnect() {
        Self.disconnects += 1
        connectionState.isConnected = false
    }
}

@MainActor final class Chrome {
    static weak var current: Chrome?
    static var starts = 0
    var onEnd: (() -> Void)?
    var sent = Date.distantPast
    var busy: Bool { pending != nil }
    private var pending: ((ChromeReply) -> Void)?
    private(set) var op: String?

    init(endpoint: Endpoint) {}
    func start() throws {
        precondition(Self.current == nil, "Two active controllers")
        Self.current = self
        Self.starts += 1
    }
    func stop() {
        pending = nil
        onEnd = nil
        if Self.current === self { Self.current = nil }
    }
    func send(_ command: [String: Any], _ callback: @escaping (ChromeReply) -> Void) {
        precondition(!busy && Self.current === self, "Overlapping or stale command")
        sent = Date()
        op = command["op"] as? String
        pending = callback
    }
    func reply(_ json: String) throws {
        guard let callback = pending else { preconditionFailure("No request") }
        pending = nil
        op = nil
        callback(try JSONDecoder().decode(ChromeReply.self, from: Data(json.utf8)))
    }
}

@MainActor final class DesktopView {
    let session: VNCSession
    var stopped = false
    init?(session: VNCSession) { self.session = session }
    func stop() { stopped = true }
    func switchRemoteInputSource(_ sender: Any?) {}
}

// Session also implements NSWindowDelegate. A list request must never open a mirror.
final class MirrorWindow: NSWindow {}
final class Board: NSView {
    let remoteID = "", number: UInt32 = 0, pid: Int32 = 0
    var desired: CGSize?, offset: Int?, last: CVPixelBuffer?
    var localAction = 0, drawableSize = CGSize.zero, box = CGRect.zero
    let remoteFocus = false, canSend = false
    init?(state: RemoteWindow, owner: Session, session: VNCSession, endpoint: Endpoint) { fatalError() }
    required init?(coder: NSCoder) { fatalError() }
    func stop() {}
    func startIfNeeded() {}
    func releaseButtons() {}
    func configure(_ state: RemoteWindow) {}
    func show(_ frame: CVPixelBuffer, redraw: Bool) {}
    func switchRemoteInputSource(_ sender: Any?) {}
}

@main @MainActor struct SessionModes {
    // Pump Session's real main-run-loop timer. Replies are delivered only by the test.
    static func wait(_ label: String, until condition: () -> Bool) {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out: " + label)
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func main() throws {
        let target = Endpoint(host: "demo.invalid", user: "tester")
        let session = Session()
        var desktop: DesktopView?
        var presentations = 0, catalogs = 0, errors = 0, notices = 0
        session.onDesktop = { desktop = $0; presentations += 1 }
        session.onList = { entries in
            precondition(entries.map(\.id) == ["1"])
            catalogs += 1
        }
        session.onError = { _ in errors += 1 }
        session.onNotice = { _ in notices += 1 }

        session.connect(target, password: UUID().uuidString, desktop: true)
        wait("login") { VNCSession.logins == 1 }
        weak var engine = VNCSession.current
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(presentations == 0 && Chrome.starts == 0, "Presented before first frame")
        engine?.deliverFrame()
        wait("direct desktop") { presentations == 1 }
        precondition(desktop?.session === engine && Chrome.starts == 0)

        session.showWindows()
        wait("window list") { Chrome.current?.op == "list" }
        precondition(desktop?.stopped == true)
        try Chrome.current!.reply(#"{"items":[{"id":"1","title":"Example","width":840,"height":520}]}"#)
        wait("catalog") { catalogs == 1 }
        // A late reply must neither reopen the picker nor overtake release.
        session.refresh()
        wait("pending refresh") { Chrome.current?.op == "list" }
        session.showDesktop()
        precondition(Chrome.current?.op == "list")
        try Chrome.current!.reply(#"{"items":[]}"#)
        wait("layout release") { Chrome.current?.op == "release" }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(presentations == 1 && Chrome.current?.busy == true, "Did not wait for release")
        try Chrome.current!.reply(#"{"done":true}"#)
        wait("back to desktop") { presentations == 2 }
        precondition(Chrome.current == nil && desktop?.session === engine)

        session.showWindows()
        wait("new controller") { Chrome.current?.op == "list" && Chrome.starts == 2 }
        try Chrome.current!.reply(#"{"error":"automation"}"#)
        wait("recover desktop") { presentations == 3 && notices > 0 }
        precondition(errors == 0 && Chrome.current == nil && desktop?.session === engine)
        precondition(VNCSession.logins == 1 && VNCSession.disconnects == 0)

        session.disconnect()
        precondition(desktop?.stopped == true && VNCSession.disconnects == 1)
        desktop = nil
        wait("release engine") { engine == nil }

        session.connect(target, password: UUID().uuidString, desktop: true)
        wait("new login") { VNCSession.logins == 2 }
        VNCSession.current?.deliverFrame()
        wait("new desktop") { presentations == 4 }
        VNCSession.current?.connectionState.isConnected = false
        wait("connection lost") { errors == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(errors == 1 && desktop?.stopped == true && VNCSession.disconnects == 2)
        precondition(Chrome.starts == 2 && presentations == 4)

        // The existing window-first route must not show a desktop after an ambiguous reply.
        session.connect(target, password: UUID().uuidString)
        wait("window login") { VNCSession.logins == 3 }
        VNCSession.current?.deliverFrame()
        wait("initial list") { Chrome.current?.op == "list" }
        try Chrome.current!.reply(#"{"items":[{"id":"1","title":"Example","width":840,"height":520}]}"#)
        wait("initial catalog") { catalogs == 2 }
        session.showDesktop()
        wait("missing acknowledgement") { Chrome.current?.op == "release" }
        try Chrome.current!.reply("{}")
        wait("release failure") { errors == 2 }
        precondition(presentations == 4 && VNCSession.disconnects == 3 && Chrome.current == nil)
        print("Session passed: direct desktop, controller release, engine reuse, recovery and disconnect")
    }
}
