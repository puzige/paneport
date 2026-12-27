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

enum VNCError: Error { case authenticationFailed(String), unsupportedFeature(String), connectionFailed(String) }

struct VNCCredentials {
    init(host: String, password: String, username: String) {}
}

@MainActor final class VNCSession {
    static weak var current: VNCSession?
    static var failure: VNCError?
    var highPerformanceFallbackReason: String?
    static var logins = 0, disconnects = 0
    struct State { var isConnected = false }
    struct Renderer { var latestComposedFrame: CVPixelBuffer? }
    var videoBandRenderer = Renderer()
    var connectionState = State()
    var isHighPerformanceMode: Bool

    init(configuration: VNCConfiguration) {
        isHighPerformanceMode = configuration.enableHighPerformanceMode
        Self.current = self
    }

    func connect(credentials: VNCCredentials) async throws {
        if let err = Self.failure { throw err }
        Self.logins += 1
        connectionState.isConnected = true
    }

    func deliverFrame(width: Int = 3840, height: Int = 2160) {
        var frame: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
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
    private(set) var request = [String: Any]()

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
        request = command
        op = command["op"] as? String
        pending = callback
    }
    func eof() {
        // Chrome.finish clears pending and onEnd before notifying Session.
        let callback = onEnd
        stop()
        callback?()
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

// Shadow only the windowing surface used by Session. Even a successful
// selection must never activate the app or create a WindowServer window.
struct NSScreen {
    static let main: NSScreen? = NSScreen()
    let backingScaleFactor: CGFloat = 2
    let frame = NSRect(x: 0, y: 0, width: 1440, height: 900)
    var visibleFrame: NSRect { frame }
}
@MainActor let NSApp = TestApp()
@MainActor final class TestApp {
    weak var keyWindow: MirrorWindow?
    func activate() {}
}
@MainActor final class MirrorWindow: NSObject {
    weak var delegate: Session?
    var contentView: NSObject?, backgroundColor: NSColor?
    var title = "", frame: NSRect, screen: NSScreen?
    var isOpaque = false, hasShadow = false, isReleasedWhenClosed = false
    var acceptsMouseMovedEvents = false, isMiniaturized = false
    let backingScaleFactor: CGFloat = 2
    var minSize = NSSize.zero, maxSize = NSSize.zero
    static func frameRect(forContentRect rect: NSRect, styleMask: NSWindow.StyleMask) -> NSRect {
        var frame = rect
        if styleMask.contains(.titled) { frame.size.height += 28 }
        return frame
    }
    init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType,
         defer: Bool, screen: NSScreen) {
        self.frame = Self.frameRect(forContentRect: contentRect, styleMask: styleMask)
        self.screen = screen
    }
    func setFrame(_ rect: NSRect, display: Bool) { frame = rect }
    func orderFront(_ sender: Any?) {}
    func orderOut(_ sender: Any?) {}
    func makeFirstResponder(_ responder: Board) {}
    func makeKeyAndOrderFront(_ sender: Any?) {
        guard NSApp.keyWindow !== self else { return }
        if let old = NSApp.keyWindow {
            old.delegate?.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: old))
        }
        NSApp.keyWindow = self
        delegate?.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: self))
    }
    func invalidateShadow() {}
    func deminiaturize(_ sender: Any?) {}
    func close() {
        delegate?.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: self))
    }
}
@MainActor final class Board: NSObject {
    let remoteID: String, number: UInt32, pid: Int32
    let viewOnly: Bool
    var desired: CGSize?, offset: Int?, last: CVPixelBuffer?
    var localAction = 0, drawableSize = CGSize.zero, box = CGRect.zero
    var bounds: CGRect { CGRect(origin: .zero, size: box.size) }
    let remoteFocus = false
    var canSend: Bool { NSApp.keyWindow?.contentView === self }
    var canHover = true, popupBlocked = false
    var confirmations = 0
    var failures = [String]()
    init?(state: RemoteWindow, owner: Session, session: VNCSession, endpoint: Endpoint) {
        remoteID = state.id
        number = state.number
        pid = state.pid
        viewOnly = state.viewOnly == true
    }
    func permits(_ input: MirrorInput) -> Bool {
        if case .hover = input { return !popupBlocked }
        return true
    }
    func confirmedInputState() { confirmations += 1 }
    func inputFailed(_ message: String) { failures.append(message) }
    func inputAccepted() {}
    func stop() {}
    func startIfNeeded() {}
    func releaseButtons() {}
    let hasPopups = false
    func expirePopups() {}
    func resignInput() {}
    func configure(_ state: RemoteWindow) { box = state.box.rect }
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

        var videoEvents = 0
        session.onFirstVideo = { ms in precondition(ms >= 0); videoEvents += 1 }
        var accepted = 0
        session.connect(target, password: UUID().uuidString, desktop: true) { accepted += 1 }
        wait("login") { VNCSession.logins == 1 }
        weak var engine = VNCSession.current
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(accepted == 0 && presentations == 0 && Chrome.starts == 0, "Presented before first frame")
        engine?.isHighPerformanceMode = false
        engine?.deliverFrame()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(accepted == 0 && videoEvents == 0 && presentations == 0, "Standard 4K was accepted")
        engine?.isHighPerformanceMode = true
        for (width, height) in [(1920,1080), (3840,1080), (1920,2160)] {
            engine?.deliverFrame(width: width, height: height)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            precondition(accepted == 0 && videoEvents == 0 && presentations == 0, "Wrong HP dimensions were accepted")
        }
        engine?.deliverFrame()
        wait("direct desktop") { presentations == 1 }
        precondition(accepted == 1 && videoEvents == 1 && desktop?.session === engine && Chrome.starts == 0)
        print("First frame gate passed: HP and both Retina dimensions required before accepting login")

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
        precondition(videoEvents == 1 && accepted == 1 && VNCSession.logins == 1 && VNCSession.disconnects == 0)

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
        session.connect(target, password: UUID().uuidString) { accepted += 1 }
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
        precondition(accepted == 2)
        session.connect(target, password: UUID().uuidString) { accepted += 1 }
        wait("cancel login") { VNCSession.logins == 4 }
        session.disconnect()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        precondition(accepted == 2, "Cancelled login must not save credentials")
        print("Session passed: direct desktop, controller release, engine reuse, recovery and disconnect")
        try controlRecovery()
        try mixedSelection()
        try viewOnlySelection()
        try nativeInputs()
        try directInputs()
        var retries = 0
        session.onAuthenticationFailure = { retries += 1 }
        let baseline = errors
        VNCSession.failure = .connectionFailed("transport")
        session.connect(target, password: UUID().uuidString)
        wait("network error") { errors == baseline + 1 }
        precondition(retries == 0)
        VNCSession.failure = .authenticationFailed("login")
        session.connect(target, password: UUID().uuidString)
        wait("login retry") { retries == 1 }
        VNCSession.failure = nil
        session.connect(target, password: UUID().uuidString)
        VNCSession.current?.highPerformanceFallbackReason = "not available"
        wait("standard fallback") { errors == baseline + 2 }
        precondition(retries == 1 && accepted == 2)
        print("Only authentication failures prompt for a retry; standard fallback is not a high-performance pass")
    }

    static func controlRecovery() throws {
        let session = Session()
        let paired = Endpoint(host:"demo.invalid",user:"tester",peerID:"paired")
        let ssh = Endpoint(host:"demo.invalid",user:"tester")
        let catalog = #"{"directInput":true,"items":[{"id":"1","title":"A","width":840,"height":520}]}"#
        let clean = #"{"items":[{"id":"1","title":"A","width":840,"height":520}]}"#
        let native = #"{"items":[{"id":"w8-32","title":"B","width":840,"height":520,"pid":8,"number":32,"bundleID":"com.apple.TextEdit"}]}"#
        let states = #"{"states":[{"id":"w8-32","number":32,"pid":8,"box":{"x":40,"y":50,"width":840,"height":520},"focus":true,"clear":true,"popups":[]}]}"#
        let empty = #"{"items":[]}"#
        var catalogs = 0, errors = 0, notices = [String](), openings = 0
        session.onList = { _ in catalogs += 1 }
        session.onError = { _ in errors += 1 }
        session.onNotice = { notices.append($0) }
        session.onMirrors = { if !$0.isEmpty { openings += 1 } }
        func selecting(_ target: Endpoint, app: Bool = false) throws -> Chrome {
            session.connect(target,password:UUID().uuidString)
            wait("fresh login") { VNCSession.current?.connectionState.isConnected == true }
            VNCSession.current?.deliverFrame()
            wait("initial paired list") { Chrome.current?.op == "list" }
            let ch = Chrome.current!
            try ch.reply(app ? native : catalog)
            session.open(ids:app ? ["w8-32"] : ["1"])
            precondition(ch.op == "select")
            return ch
        }
        let first = try selecting(paired)
        precondition(first.request["directInput"] as? Bool == true)
        let original = VNCSession.current!, logins = VNCSession.logins, starts = Chrome.starts
        let stale = first.onEnd
        first.eof()
        wait("one controller replacement") { Chrome.current?.op == "list" }
        let replacement = Chrome.current!
        stale?()
        precondition(Chrome.starts == starts+1 && Chrome.current === replacement && first !== replacement)
        precondition(!session.directInput && notices.isEmpty && errors == 0)
        try replacement.reply(clean)
        precondition(VNCSession.current === original && VNCSession.logins == logins && original.connectionState.isConnected)
        precondition(openings == 0 && !replacement.busy && notices.count == 1 && notices[0].contains("重新选择"))
        session.open(ids:["1"])
        precondition(replacement.op == "select" && replacement.request["directInput"] == nil)
        replacement.eof()
        precondition(!original.connectionState.isConnected && Chrome.current == nil && errors == 1)
        let failed = try selecting(paired,app:true)
        failed.eof()
        wait("recovery list") { Chrome.current?.op == "list" }
        Chrome.current!.eof()
        precondition(Chrome.current == nil && errors == 2)
        let legacy = try selecting(ssh)
        legacy.eof()
        precondition(Chrome.current == nil && errors == 3)
        let desktop = try selecting(paired)
        session.showDesktop()
        desktop.eof()
        precondition(Chrome.current == nil && errors == 4)
        let active = try selecting(paired,app:true)
        try active.reply(states)
        active.eof()
        precondition(openings == 1 && Chrome.current == nil && errors == 5)

        let release = try selecting(paired,app:true)
        try release.reply(states)
        let count = catalogs
        wait("poll outstanding") { release.busy }
        session.refresh()
        try release.reply(states)
        wait("release list") { release.op == "list" }
        try release.reply(empty)
        precondition(catalogs == count && !release.busy)
        let start = ContinuousClock.now
        wait("delayed native list") { release.op == "list" }
        precondition(ContinuousClock.now - start >= .milliseconds(280))
        try release.reply(empty)
        precondition(catalogs == count+1 && !release.busy && openings == 2)
        do {
            session.refresh()
            try release.reply(native)
            session.open(ids:["w8-32"])
            try release.reply(states)
            session.refresh()
            try release.reply(empty)
            session.disconnect()
            let next = try selecting(paired,app:true)
            RunLoop.main.run(until:Date().addingTimeInterval(0.42))
            precondition(Chrome.current === next && next.op == "select" && errors == 5)
            try next.reply(states)
            precondition(openings == 4)
        }
        session.disconnect()
        print("Paired selection EOF recovers one control channel only. Native release retries one empty catalog.")
    }

    static func mixedSelection() throws {
        let session = Session()
        let target = Endpoint(host: "demo.invalid", user: "tester", peerID: "paired")
        let list = #"{"directInput":true,"items":[{"id":"1","title":"A","width":840,"height":520},{"id":"w8-32","title":"B","width":840,"height":520,"pid":8,"number":32,"bundleID":"com.apple.TextEdit","appName":"TextEdit"}]}"#
        let states = #"{"states":[{"id":"1","number":30,"pid":6,"box":{"x":10,"y":50,"width":840,"height":520},"focus":true,"clear":true,"popups":[]},{"id":"w8-32","number":32,"pid":8,"box":{"x":40,"y":50,"width":840,"height":520},"focus":false,"clear":false,"popups":[]}]}"#
        session.connect(target, password: UUID().uuidString)
        wait("mixed login") { VNCSession.current?.connectionState.isConnected == true }
        VNCSession.current?.deliverFrame()
        wait("mixed list") { Chrome.current?.op == "list" }
        let ch = Chrome.current!
        var opened = [Item]()
        session.onMirrors = { opened = $0 }
        for valid in [false,true] {
            try ch.reply(list)
            session.open(ids:["1","w8-32"])
            precondition(ch.op == "select" && ch.request["directInput"] == nil)
            try ch.reply(valid ? states : states.replacingOccurrences(of: #""pid":8"#, with: #""pid":9"#))
            if !valid { precondition(ch.op == "list" && opened.isEmpty) }
        }
        precondition(opened.count == 2 && opened[1].applicationID == "com.apple.TextEdit" && !session.directInput)
        session.disconnect()
        print("Mixed Chrome and native selection, process replacement and foreground-only routing passed")
    }

    static func viewOnlySelection() throws {
        let session = Session()
        let target = Endpoint(host:"fixture.invalid", user:"tester", peerID:"paired")
        let item = #"{"id":"w8-32","title":"Draft","width":840,"height":520,"pid":8,"number":32,"bundleID":"com.apple.TextEdit","instance":"run-a","viewOnly":true}"#
        let state = #"{"id":"w8-32","pid":8,"number":32,"bundleID":"com.apple.TextEdit","instance":"run-a","viewOnly":true,"box":{"x":0,"y":0,"width":840,"height":520},"focus":false,"clear":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}"#
        let list = #"{"directInput":true,"items":["# + item + "]}"
        let reply = #"{"states":["# + state + "]}"
        let upgraded = reply.replacingOccurrences(of: #""viewOnly":true,"#, with: "")
        let reused = reply.replacingOccurrences(of: "run-a", with: "run-b")
        let rebound = reply.replacingOccurrences(of: "com.apple.TextEdit", with: "com.apple.Preview")
        let resized = reply.replacingOccurrences(of: "840", with: "841")
        var opened = [Item]()
        session.onMirrors = { opened = $0 }
        session.connect(target, password: UUID().uuidString)
        wait("view-only login") { VNCSession.current?.connectionState.isConnected == true }
        VNCSession.current?.deliverFrame()
        wait("view-only list") { Chrome.current?.op == "list" }
        let ch = Chrome.current!
        func select(_ catalog: String = list) throws {
            try ch.reply(catalog)
            session.open(ids:["w8-32"])
            precondition(ch.op == "select" && ch.request["directInput"] == nil)
        }
        for bad in [upgraded, reused, rebound, resized] {
            try select()
            try ch.reply(bad)
            precondition(ch.op == "list" && opened.isEmpty)
        }
        try select()
        try ch.reply(reply)
        precondition(opened.count == 1 && opened[0].viewOnly == true && !session.directInput)
        let window = NSApp.keyWindow!, board = window.contentView as! Board
        precondition(board.viewOnly && window.title.contains("只读") && !session.allowsInput(board))
        session.reveal(id:board.remoteID)
        session.requestFocus(board)
        session.windowDidBecomeKey(Notification(name:NSWindow.didBecomeKeyNotification, object:window))
        window.frame.size.width = 2300
        session.windowDidMove(Notification(name:NSWindow.didMoveNotification, object:window))
        session.windowDidResize(Notification(name:NSWindow.didResizeNotification, object:window))
        precondition(board.desired == nil && board.offset == nil)
        wait("view-only poll") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(upgraded)
        precondition(ch.op == "list" && opened.isEmpty)
        func large(_ json: String) -> String {
            json.replacingOccurrences(of: "840", with:"2500").replacingOccurrences(of:"520", with:"2000")
        }
        try select(large(list))
        try ch.reply(large(reply))
        let fitted = NSApp.keyWindow!, largeBoard = fitted.contentView as! Board
        precondition(largeBoard.box.size == CGSize(width:2500,height:2000))
        precondition(NSScreen.main!.visibleFrame.contains(fitted.frame))
        precondition(fitted.frame.size == CGSize(width:1090,height:900))
        session.close(id:largeBoard.remoteID)
        precondition(ch.op == "list" && opened.isEmpty)
        let chrome = #"{"id":"1","title":"Tab","width":840,"height":520}"#
        let chromeState = #"{"id":"1","pid":6,"number":30,"box":{"x":0,"y":0,"width":840,"height":520},"focus":true,"clear":true}"#
        try ch.reply(#"{"directInput":true,"items":["# + item + "," + chrome + "]}")
        session.open(ids:["w8-32","1"])
        precondition(ch.op == "select" && ch.request["directInput"] == nil)
        try ch.reply(#"{"states":["# + state + "," + chromeState + "]}")
        precondition(opened.count == 2)
        session.reveal(id:"1")
        session.reveal(id:"w8-32")
        wait("cancel stale focus") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(#"{"states":["# + state + "," + chromeState + "]}")
        session.close(id:"1")
        wait("drop interactive window") { ch.busy }
        precondition(ch.op == "drop" && ch.request["id"] as? String == "1")
        try ch.reply(reply)
        precondition(opened.count == 1 && opened.first?.viewOnly == true)
        wait("view-only survivor") { ch.busy }
        precondition(ch.op == "poll")
        session.disconnect()
        print("Read-only selection, identity, focus, local fit, close and capability revalidation passed")
    }

    static func nativeInputs() throws {
        let session = Session()
        let target = Endpoint(host:"fixture.invalid", user:"tester", peerID:"paired")
        let item = #"{"id":"w8-32","title":"Editor","width":1800,"height":1100,"pid":8,"number":32,"bundleID":"com.apple.TextEdit","instance":"run-a"}"#
        let viewer = #"{"id":"w9-33","title":"Viewer","width":840,"height":520,"pid":9,"number":33,"bundleID":"com.apple.Preview","instance":"run-b","viewOnly":true}"#
        let chrome = #"{"id":"1","title":"Tab","width":840,"height":520}"#
        let list = #"{"directInput":true,"nativeInput":true,"items":["# + [item, viewer, chrome].joined(separator:",") + "]}"
        let editorState = #"{"id":"w8-32","pid":8,"number":32,"bundleID":"com.apple.TextEdit","instance":"run-a","nativeInput":true,"box":{"x":-2200,"y":37,"width":1800,"height":1100},"focus":false,"clear":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}"#
        let viewerState = #"{"id":"w9-33","pid":9,"number":33,"bundleID":"com.apple.Preview","instance":"run-b","viewOnly":true,"box":{"x":0,"y":0,"width":840,"height":520},"focus":false,"clear":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}"#
        let poll = #"{"states":["# + editorState + "," + viewerState + "]}"
        let selected = #"{"nativeInput":true,"# + poll.dropFirst()
        let state = try JSONDecoder().decode(RemoteWindow.self, from: Data(editorState.utf8))
        let ok = #"{"done":true}"#
        var notices = [String]()
        session.onNotice = { notices.append($0) }
        session.connect(target, password: UUID().uuidString)
        wait("native login") { VNCSession.current?.connectionState.isConnected == true }
        VNCSession.current?.deliverFrame()
        wait("native list") { Chrome.current?.op == "list" }
        let ch = Chrome.current!
        try ch.reply(list)
        session.open(ids:["w8-32", "1"])
        precondition(!ch.busy && notices.count == 1, "Mixed input routes must not degrade to foreground")
        session.open(ids:["1", "w9-33"])
        precondition(!ch.busy && notices.count == 2, "A viewer must not force Chrome to the foreground")
        func select() {
            session.open(ids:["w8-32","w9-33"])
            precondition(ch.op == "select" && ch.request["nativeInput"] as? Bool == true && ch.request["directInput"] == nil)
        }
        for invalid in [poll, #"{"directInput":true,"# + selected.dropFirst(),
                        selected.replacingOccurrences(of:"run-a", with:"replacement"),
                        selected.replacingOccurrences(of:editorState, with:editorState.replacingOccurrences(of:#""nativeInput":true,"#, with:""))] {
            select()
            try ch.reply(invalid)
            precondition(ch.op == "list" && !session.directInput && !session.nativeInput)
            try ch.reply(list)
        }
        select()
        try ch.reply(selected)
        let window = NSApp.keyWindow!, board = window.contentView as! Board
        precondition(session.nativeInput && session.directInput && session.allowsInput(board))
        precondition(window.frame.size == CGSize(width:1426, height:900) && board.box == state.box.rect)
        let bounds = CGRect(x:0,y:0,width:1426,height:872)
        precondition(MirrorInput.contentPoint(CGPoint(x:713,y:436), in:bounds, size:board.box.size) == CGPoint(x:900,y:550))
        precondition(MirrorInput.contentPoint(CGPoint(x:1426,y:0), in:bounds, size:board.box.size) == nil)
        for action in [MirrorInput.scroll(x:1800,y:1,dx:0,dy:1), .scroll(x:5,y:5,dx:0,dy:0),
                       .scroll(x:0,y:1,dx:-2049,dy:3)] {
            precondition(action.command(id:board.remoteID, number:board.number, box:board.box, nativeInput:true) == nil)
        }
        window.frame.size.width = 2300
        session.windowDidMove(Notification(name:NSWindow.didMoveNotification, object:window))
        session.windowDidResize(Notification(name:NSWindow.didResizeNotification, object:window))
        session.requestFocus(board)
        precondition(board.desired == nil && board.offset == nil)
        wait("native poll without layout commands") { ch.busy }
        precondition(ch.op == "poll")
        let click = MirrorInput.click(x:900,y:550,button:0,count:1,mods:0)
        let selectAll = MirrorInput.key(code:0,mods:8)
        let text = MirrorInput.text("中文")
        session.enqueue(click, for:board)
        for _ in 0..<100 { session.enqueue(.scroll(x:900,y:610,dx:0,dy:-2), for:board) }
        session.enqueue(selectAll, for:board)
        session.enqueue(text, for:board)
        try ch.reply(poll)
        func verify(_ expected: MirrorInput) throws {
            wait("native input") { ch.busy }
            if ch.op == "poll" { try ch.reply(poll); wait("native queued input") { ch.busy } }
            precondition(ch.op == "input")
            let request = try HostInputRequest(ch.request, for:state)
            precondition(request.action == expected && request.id == board.remoteID)
        }
        for expected in [click, .scroll(x:900,y:610,dx:0,dy:-200), selectAll, text] {
            try verify(expected)
            try ch.reply(ok)
        }
        session.enqueue(click, for:board)
        try verify(click)
        session.enqueue(text, for:board)
        session.reveal(id:"w9-33")
        let reader = NSApp.keyWindow!.contentView as! Board
        precondition(reader.viewOnly && !session.allowsInput(reader))
        session.enqueue(click, for:reader)
        try ch.reply(ok)
        wait("read-only cancels native queue") { ch.busy }
        precondition(ch.op == "poll" && !reader.failures.isEmpty)
        try ch.reply(poll)
        session.reveal(id:"w8-32")
        wait("revalidate mode") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(poll.replacingOccurrences(of:#""nativeInput":true,"#, with:""))
        precondition(ch.op == "list" && !session.directInput && !session.nativeInput)
        try ch.reply(list)
        session.open(ids:["w9-33"])
        precondition(ch.op == "select" && ch.request["nativeInput"] == nil && ch.request["directInput"] == nil)
        try ch.reply(#"{"states":["# + viewerState + "]}")
        precondition(!session.nativeInput && !session.directInput)
        session.refresh()

        // Same process, title, size and position. Only the window IDs differ.
        func sibling(_ json: String) -> String {
            json.replacingOccurrences(of:"w8-32", with:"w8-34")
                .replacingOccurrences(of:#""number":32"#, with:#""number":34"#)
        }
        let stacked = poll.replacingOccurrences(of:viewerState, with:sibling(editorState))
        try ch.reply(list.replacingOccurrences(of:viewer, with:sibling(item)))
        session.open(ids:["w8-32","w8-34"])
        precondition(ch.request["nativeInput"] as? Bool == true)
        try ch.reply(#"{"nativeInput":true,"# + stacked.dropFirst())
        let behind = NSApp.keyWindow!.contentView as! Board
        wait("overlap poll") { ch.busy }
        precondition(ch.op == "poll")
        session.enqueue(click, for:behind)
        session.enqueue(text, for:behind)
        session.reveal(id:"w8-34")
        let siblingBoard = NSApp.keyWindow!.contentView as! Board
        session.enqueue(click, for:siblingBoard)
        session.enqueue(selectAll, for:siblingBoard)
        try ch.reply(stacked)
        precondition(ch.op == "input" && ch.request["id"] as? String == "w8-34" &&
                     ch.request["kind"] as? String == "click" && ch.request["number"] as? UInt32 == 34)
        try ch.reply(#"{"error":"focus"}"#)
        wait("rejected click cancels shortcut") { ch.busy }
        precondition(ch.op == "poll" && siblingBoard.failures.count == 1)
        try ch.reply(stacked)
        precondition(!ch.busy)
        session.disconnect()
        print("Native background negotiation, local geometry, scroll coalescing, shortcuts, text, read-only and revocation passed")
    }

    static func directInputs() throws {
        let session = Session()
        let target = Endpoint(host: "demo.invalid", user: "tester", peerID: "paired")
        let list = #"{"directInput":true,"items":[{"id":"1","title":"A","width":840,"height":520},{"id":"2","title":"B","width":840,"height":520}]}"#
        let poll = #"{"states":[{"id":"1","number":30,"pid":6,"box":{"x":10,"y":50,"width":840,"height":520},"focus":false,"clear":false,"popups":[]},{"id":"2","number":31,"pid":6,"box":{"x":40,"y":50,"width":840,"height":520},"focus":false,"clear":false,"popups":[]}]}"#
        let legacyDirect = poll.replacingOccurrences(of: #""states""#, with: #""directInput":true,"states""#)
        let selected = legacyDirect.replacingOccurrences(of: #""states""#, with: #""hover":true,"states""#)
        let states = try JSONDecoder().decode(ChromeReply.self, from: Data(poll.utf8)).states!
        let ok = #"{"done":true}"#
        session.connect(target, password: UUID().uuidString)
        wait("paired login") { VNCSession.current?.connectionState.isConnected == true }
        VNCSession.current?.deliverFrame()
        wait("paired list") { Chrome.current?.op == "list" }
        let ch = Chrome.current!
        func select() throws {
            try ch.reply(list)
            session.open(ids: ["1", "2"])
            precondition(ch.op == "select" && ch.request["directInput"] as? Bool == true)
        }
        try select()
        try ch.reply(poll)
        precondition(!session.directInput && ch.op == "list", "Missing confirmation must fail closed")
        try select()
        ch.sent = Date().addingTimeInterval(-1)
        try ch.reply(selected)
        precondition(session.directInput)
        let first = NSApp.keyWindow!.contentView as! Board
        precondition(session.allowsInput(first) && first.confirmations == 1, "Slow selection lost its lease")
        session.reveal(id: "2")
        let second = NSApp.keyWindow!.contentView as! Board
        session.reveal(id: "1")
        let click = MirrorInput.click(x: 15, y: 44, button: 0, count: 2, mods: 5)
        let key = MirrorInput.key(code: 37, mods: RemoteKeys.modifiers([.command]))
        let unsupported: [MirrorInput] = [.scroll(x: 100, y: 200, dx: 0, dy: 2),
            .click(x: 15, y: 44, button: 1, count: 1, mods: 0),
            .click(x: 15, y: 44, button: 0, count: 1, mods: RemoteKeys.modifiers(.control))]
        for action in unsupported {
            precondition(action.command(id: first.remoteID, number: first.number, box: first.box) == nil)
        }
        let text = MirrorInput.text("中文")
        func verify(_ action: MirrorInput, target: Int = 0) throws {
            wait("input") { ch.busy }
            // The timer can make a state poll due between two throttled points.
            if ch.op == "poll" {
                try ch.reply(poll)
                wait("input after poll") { ch.busy }
            }
            precondition(ch.op == "input", "Expected \(action), got \(ch.request)")
            let request = try HostInputRequest(ch.request, for: states[target])
            precondition(request.action == action)
        }
        session.requestFocus(first)
        wait("poll without focus") { ch.busy }
        precondition(ch.op == "poll")
        var cursors = [String?]()
        let pointing = #"{"done":true,"cursor":"hand"}"#
        func hover(_ x: Int, _ board: Board) {
            session.hover(x: x, y: 80, for: board) { cursors.append($0) }
        }

        // Motion needs neither a click nor key status. While a poll is busy
        // even a long burst retains only the last point.
        precondition(!second.canSend && !second.remoteFocus)
        for x in 1...100 { hover(x, second) }
        ch.sent = Date().addingTimeInterval(-1)
        try ch.reply(poll)
        precondition(session.allowsInput(second) && second.confirmations == 2, "Slow poll lost its lease")
        try verify(.hover(x: 100, y: 80), target: 1)
        let firstMotion = ch.sent

        // A → B → A while a response is in flight cannot restore an older
        // cursor. Real input on the key window takes priority over motion.
        hover(110, first)
        hover(120, second)
        session.cancelHover(first)
        session.enqueue(click, for: first)
        session.enqueue(key, for: first)
        session.enqueue(text, for: first)
        try ch.reply(pointing)
        precondition(cursors.isEmpty)
        try verify(click)
        try ch.reply(ok)
        try verify(.key(code: 37, mods: 8))
        try ch.reply(ok)
        try verify(text)
        try ch.reply(ok)
        try verify(.hover(x: 120, y: 80), target: 1)
        precondition(ch.sent.timeIntervalSince(firstMotion) >= 0.032)
        try ch.reply(pointing)
        precondition(cursors == ["hand"] && first.canSend && !second.canSend)

        // A failed hover does not clear a queued key or produce an input error.
        hover(130, second)
        try verify(.hover(x: 130, y: 80), target: 1)
        session.enqueue(key, for: first)
        try ch.reply(#"{"error":"blocked"}"#)
        precondition(cursors == ["hand", nil] && first.failures.isEmpty && second.failures.isEmpty)
        try verify(key)
        try ch.reply(ok)

        // Cancellation and a disappearing surface both invalidate a late reply.
        for x in [140, 150] {
            hover(x, second)
            try verify(.hover(x: x, y: 80), target: 1)
            if x == 140 { session.cancelHover(second) } else { second.canHover = false }
            try ch.reply(pointing)
            second.canHover = true
        }
        precondition(cursors.count == 2)
        wait("periodic poll despite motion") { ch.busy }
        precondition(ch.op == "poll")
        hover(160, second)
        second.popupBlocked = true
        try ch.reply(poll)
        wait("popup prevents queued hover") { ch.busy }
        precondition(ch.op == "poll")
        second.popupBlocked = false
        try ch.reply(poll)

        // A rejected click discards dependent keys, then requests a new poll.
        session.enqueue(click, for: first)
        session.enqueue(text, for: first)
        try verify(click)
        try ch.reply(#"{"error":"focus"}"#)
        precondition(first.failures.count == 1)
        wait("refresh after rejection") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(poll)
        precondition(!ch.busy)

        // A late failure on A cannot discard B's click or send A's queued key.
        session.enqueue(click, for: first)
        session.enqueue(key, for: first)
        try verify(click)
        session.reveal(id: "2")
        session.enqueue(click, for: second)
        try ch.reply(#"{"error":"blocked"}"#)
        try verify(click, target: 1)
        precondition(first.failures.count == 1 && second.failures.isEmpty)
        session.enqueue(text, for: second)
        hover(170, first)
        RunLoop.main.run(until: Date().addingTimeInterval(0.63))
        precondition(!session.allowsInput(second), "Only a fresh controller reply may renew direct input")
        try ch.reply(ok)
        precondition(ch.op == "poll")
        try ch.reply(poll)
        precondition(session.allowsInput(second) && !ch.busy && second.failures.count == 1, "Must discard expired input")
        wait("discard expired hover") { ch.busy }
        precondition(ch.op == "poll" && cursors.count == 2 && first.failures.count == 1)
        try ch.reply(poll)

        session.enqueue(click, for: second)
        session.enqueue(key, for: second)
        try verify(click, target: 1)
        session.refresh()
        try ch.reply(ok)
        wait("refresh cancels queue") { ch.busy }
        precondition(ch.op == "list" && !session.directInput)

        try select()
        try ch.reply(selected)
        hover(175, NSApp.keyWindow!.contentView as! Board)
        try verify(.hover(x: 175, y: 80))
        session.refresh()
        try ch.reply(pointing)
        wait("discard hover from old stream") { ch.busy }
        precondition(ch.op == "list" && cursors.count == 2)

        // An older paired peer can still accept clicks but not the new kind.
        try select()
        try ch.reply(legacyDirect)
        let older = NSApp.keyWindow!.contentView as! Board
        precondition(session.directInput)
        hover(180, older)
        wait("older host receives no hover") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(poll)
        session.enqueue(click, for: older)
        try verify(click)
        try ch.reply(ok)
        session.refresh()
        try ch.reply(list.replacingOccurrences(of: #""directInput":true,"#, with: ""))
        session.open(ids: ["1", "2"])
        precondition(ch.op == "select" && ch.request["directInput"] == nil)
        try ch.reply(poll)
        session.reveal(id: "2")
        wait("legacy focus") { ch.busy }
        precondition(ch.op == "focus" && !session.directInput)
        ch.sent = Date().addingTimeInterval(-1)
        try ch.reply(poll)
        let legacy = NSApp.keyWindow!.contentView as! Board
        precondition(!session.allowsInput(legacy) && legacy.confirmations == 0, "Legacy time guard changed")
        wait("legacy poll") { ch.busy }
        precondition(ch.op == "poll")
        session.recheckAfterMenu()
        try ch.reply(poll)
        precondition(!session.allowsInput(legacy), "Poll started before menu closed")
        wait("fresh menu state") { ch.busy }
        precondition(ch.op == "poll")
        try ch.reply(poll)
        precondition(session.allowsInput(legacy))
        session.disconnect()

        // Unpaired connections never opt into a capability from their list.
        session.connect(Endpoint(host: "demo.invalid", user: "tester"), password: UUID().uuidString)
        wait("legacy login") { VNCSession.current?.connectionState.isConnected == true }
        VNCSession.current?.deliverFrame()
        wait("legacy list") { Chrome.current?.op == "list" }
        try Chrome.current!.reply(list)
        session.open(ids: ["1", "2"])
        precondition(Chrome.current?.op == "select" && Chrome.current?.request["directInput"] == nil)
        try Chrome.current!.reply(selected)
        precondition(Chrome.current?.op == "list" && !session.directInput)
        session.disconnect()

        let composer = InputComposer()
        var commits = [String]()
        composer.commit = { commits.append($0) }
        let noRange = NSRange(location: NSNotFound, length: 0)
        composer.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: noRange)
        precondition(composer.hasMarkedText() && composer.selectedRange().location == 5 && commits.isEmpty)
        composer.insertText(NSAttributedString(string: "中"), replacementRange: noRange)
        precondition(commits == ["中"] && !composer.hasMarkedText())
        precondition(InputComposer.issue(with: String(repeating: "中", count: 64)) == nil)
        for invalid in [String(repeating: "中", count: 65), "😀", "a\nb"] {
            precondition(InputComposer.issue(with: invalid) != nil)
        }
        print("Direct input passed: negotiation, hover, command ordering, refusal, expiry, cancellation, legacy focus and IME")
    }
}
