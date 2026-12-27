import Foundation
import Darwin
import os

/// A peer knows controller IDs from a catalog, but the capture APIs use
/// WindowServer IDs. Only replies from the bundled controller bind the two.
struct HostWindow: Hashable {
    let number: UInt32
    let pid: Int32
}

private extension RemoteWindow {
    var target: HostWindow { HostWindow(number: number, pid: pid) }
}

struct HostScope {
    struct PopupGrant: Equatable {
        let parent: HostWindow
        let popup: RemotePopup
    }

    private var catalog = [String: Item]()
    // Preview grants outlive the listing pipe. Keep only the identity, not titles.
    private var grants = [HostWindow: Item.Identity]()

    func nativeBundle(_ window: HostWindow) -> String? {
        guard let app = grants[window]?.application, app != "com.google.Chrome" else { return nil }
        return app
    }

    func instance(_ window: HostWindow) -> String? { grants[window]?.instance }
    private var expires: TimeInterval = 0
    private var selected = [String: RemoteWindow]()
    private var inputExpiry: TimeInterval = 0
    private(set) var directInput = false
    private(set) var popups = [HostWindow: PopupGrant]()
    private(set) var popupExpiry: TimeInterval = 0

    func permits(_ window: HostWindow, video: Bool,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if selected.values.contains(where: { $0.target == window }) { return true }
        guard !video else { return false }
        return (now < expires && grants[window] != nil) ||
            (now < popupExpiry && popups[window] != nil)
    }

    struct Command {
        let bytes: Data
        let op: String
        let ids: [String]
        let directInput: Bool
        // Peer.route clears the outgoing scope before the select reply.
        let catalog: [String: Item]
    }

    enum Request {
        case controller(Command)
        case input(HostInputRequest, RemoteWindow)
    }

    fileprivate struct RejectedHover: Error {
        let reason: String
    }

    // A 512-byte string of JSON escapes can exceed the controller's 1 KiB limit.
    static let lineLimit = 4096

    // Re-encode after validation. Never pass peer bytes to osascript as code
    // or copy a second JSON value into the controller's input stream.
    func request(_ line: Data, directInputEnabled: Bool = false,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> Request {
        let denied = CocoaError(.fileReadNoPermission)
        guard line.count <= Self.lineLimit,
              let fields = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let op = fields["op"] as? String else { throw denied }
        if op == "input" {
            do {
                guard directInputEnabled, directInput, !selected.isEmpty else { throw HostInputRequest.Rejection.unavailable }
                guard now < inputExpiry, let id = fields["id"] as? String, let state = selected[id],
                      catalog[id]?.isChrome == true, state.viewOnly != true
                else { throw HostInputRequest.Rejection.stale }
                return .input(try HostInputRequest(fields, for: state), state)
            } catch where fields["kind"] as? String == "hover" {
                // A late or invalid pointer sample cannot invalidate a verified click.
                throw RejectedHover(reason: (error as? HostInputRequest.Rejection)?.rawValue ?? "unsupported")
            }
        }
        guard line.count <= 1024 else { throw denied }
        func integer(_ name: String, in range: ClosedRange<Int>) -> Bool {
            guard let value = hostInteger(fields[name]) else { return false }
            return range.contains(value)
        }
        var keys: Set<String> = ["op"]
        var ids = Array(selected.keys)
        var direct = directInput
        switch op {
        case "list", "release":
            ids.removeAll()
            direct = op == "list" && directInputEnabled
        case "select":
            keys.formUnion(["ids", "width", "height"])
            direct = fields["directInput"] != nil
            if direct {
                keys.insert("directInput")
                guard let flag = fields["directInput"] as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { throw denied }
                guard directInput, directInputEnabled else { throw HostInputRequest.Rejection.unavailable }
            }
            guard selected.isEmpty, let chosen = fields["ids"] as? [String],
                  (1...2).contains(chosen.count), Set(chosen).count == chosen.count,
                  chosen.allSatisfy({ catalog[$0] != nil }),
                  integer("width", in: 320...16384), integer("height", in: 240...16384)
            else { throw denied }
            if direct && chosen.contains(where: { catalog[$0]?.isChrome != true }) { throw denied }
            ids = chosen
        case "poll":
            guard !selected.isEmpty else { throw denied }
        case "focus", "drop", "size", "pan":
            keys.insert("id")
            guard let id = fields["id"] as? String, let state = selected[id],
                  op == "drop" || state.viewOnly != true else { throw denied }
            if op == "focus" && directInput { throw denied }
            if op == "drop" {
                guard ids.count == 2 else { throw denied }
                ids.removeAll { $0 == id }
            } else if op == "size" {
                keys.formUnion(["width", "height"])
                guard integer("width", in: 540...2048), integer("height", in: 340...960)
                else { throw denied }
            } else if op == "pan" {
                keys.insert("x")
                guard integer("x", in: -128...0) else { throw denied }
            }
        default: throw denied
        }
        guard Set(fields.keys) == keys else { throw denied }
        let bytes = try JSONSerialization.data(withJSONObject: fields) + Data([10])
        return .controller(Command(bytes: bytes, op: op, ids: ids, directInput: direct,
                                   catalog: op == "select" ? catalog : [:]))
    }

    mutating func receive(_ command: Command, reply: ChromeReply,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        let previous = selected
        let bindings = command.op == "select" ? command.catalog : catalog
        self = HostScope()
        guard reply.error == nil, command.op != "release" else { return }
        // Publish no partial grants if a later entry fails validation.
        var next = HostScope()
        next.directInput = command.directInput
        if command.op == "list" {
            guard let items = reply.items else { throw invalid }
            var numbers = Set<UInt32>()
            var owners = [Int32: Item.Identity]()
            for item in items {
                let numeric = item.id.utf8.allSatisfy { (48...57).contains($0) }
                guard !item.id.isEmpty, item.id.utf8.count <= 32,
                      next.catalog[item.id] == nil else { throw invalid }
                if numeric {
                    // Older Chrome controllers can identify a window only at selection.
                    guard item.isChrome, item.viewOnly != true, item.instance == nil,
                          (item.number == nil) == (item.pid == nil) else { throw invalid }
                } else {
                    guard let number = item.number, let pid = item.pid,
                          let bundle = item.bundleID, NativeWindows.supports(bundle),
                          item.instance?.isEmpty != true,
                          item.id == NativeWindows.identifier(pid, number) else { throw invalid }
                    if item.viewOnly == true {
                        let frame = CGRect(x:0, y:0, width:item.width, height:item.height)
                        guard item.instance != nil, WindowInventory.supportedSize(frame) else { throw invalid }
                    }
                }
                next.catalog[item.id] = item
                guard let number = item.number, let pid = item.pid else { continue }
                guard number > 0, pid > 0, numbers.insert(number).inserted else { throw invalid }
                if let owner = owners[pid] {
                    guard owner.application == item.applicationID, owner.instance == item.instance else { throw invalid }
                }
                owners[pid] = item.identity
                next.grants[HostWindow(number: number, pid: pid)] = item.identity
            }
            next.expires = now + 90
        } else {
            guard let states = reply.states, states.count == command.ids.count,
                  Set(states.map(\.id)) == Set(command.ids),
                  Set(states.map(\.number)).count == states.count else { throw invalid }
            for state in states {
                guard let item = bindings[state.id], state.matches(item),
                      command.op == "select" || previous[state.id]?.target == state.target else { throw invalid }
                if item.isChrome {
                    // An unnumbered legacy item cannot claim a different listed
                    // window, a native application's PID, or a replacement Chrome.
                    if item.number == nil, command.op == "select" {
                        guard !bindings.values.contains(where: {
                            $0.number == state.number ||
                            ($0.isChrome ? $0.pid != nil && $0.pid != state.pid : $0.pid == state.pid)
                        }) else { throw invalid }
                    }
                } else {
                    guard !command.directInput, NativeWindows.supports(item.applicationID),
                          let panels = state.popups else { throw invalid }
                    for panel in panels where !(101...104).contains(panel.layer) {
                        guard state.active == true, panels.count == 1, panel.layer == 200,
                              panel.box.height == 28, (64...900).contains(panel.box.width),
                              PopupLayout.screen.contains(panel.box.rect),
                              panel.box.rect.intersects(state.box.rect) else { throw invalid }
                    }
                }
                next.catalog[state.id] = item
                next.grants[state.target] = item.identity
                next.selected[state.id] = state
            }
            if next.directInput { next.inputExpiry = now + 0.6 }
            next.grantPopups(now: now)
        }
        self = next
    }

    // Only the active, controllable parent can lend its PID to a popup.
    // Never carry popup access across a poll or grant it for a video stream.
    private mutating func grantPopups(now: TimeInterval) {
        let active = selected.values.filter { $0.viewOnly != true && $0.active == true }
        guard active.count == 1, let state = active.first else { return }
        let layout = PopupLayout(state)
        guard layout.active, !layout.popups.isEmpty else { return }
        guard !layout.popups.contains(where: { panel in
            selected.values.contains(where: { $0.number == panel.number })
        }) else { return }
        for panel in layout.popups {
            let target = HostWindow(number: panel.number, pid: state.pid)
            popups[target] = PopupGrant(parent: state.target, popup: panel)
        }
        popupExpiry = now + 0.6
    }

    mutating func clearPopups() {
        popups.removeAll()
        popupExpiry = 0
    }

    // Browsing closes the list channel before reading the preview frames.
    mutating func disconnected() {
        catalog.removeAll()
        selected.removeAll()
        directInput = false
        inputExpiry = 0
        clearPopups()
    }
}

private final class HostPipe: Sendable {
    let server: FileHandle
    let reader: FileHandle
    let writer: FileHandle?
    let target: HostWindow?
    let video: Bool
    let popup: HostScope.PopupGrant?
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var stopped: Bool { cancelled.withLock { $0 } }

    init(target: HostWindow? = nil, video: Bool = false, popup: HostScope.PopupGrant? = nil) throws {
        self.target = target
        self.video = video
        self.popup = popup
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw CocoaError(.fileReadUnknown) }
        server = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        reader = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var flag: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
        }
        if target == nil {
            let fd = fcntl(fds[1], F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            writer = nil
        }
    }

    func cancel() {
        let shouldCancel = cancelled.withLock { stopped in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldCancel else { return }
        // Keep the descriptor alive until the worker has returned. Shutdown
        // interrupts blocked reads and tells the encoder to release the stream.
        shutdown(server.fileDescriptor, SHUT_RDWR)
    }

    func channel() -> LocalChannel {
        LocalChannel(read: reader, write: writer, onClose: { [weak self] in self?.cancel() })
    }
}

private struct HostLines {
    let file: FileHandle
    private var pending = Data()
    init(_ file: FileHandle) { self.file = file }

    mutating func next(limit: Int, control: HostPipe? = nil, deadline: ContinuousClock.Instant? = nil) throws -> Data? {
        while true {
            if let control {
                guard !control.stopped, deadline.map({ .now < $0 }) ?? true else {
                    throw NativeWindows.Failure.changed
                }
            }
            if let end = pending.firstIndex(of: 10) {
                let line = pending[..<end]
                guard line.count <= limit else { throw CocoaError(.fileReadTooLarge) }
                pending.removeSubrange(...end)
                return Data(line)
            }
            guard pending.count <= limit else { throw CocoaError(.fileReadTooLarge) }
            // A script blocked in an Apple Event must not keep native windows
            // waiting on disconnect or indefinitely delay their first list.
            if control != nil {
                var event = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&event, 1, 100)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw CocoaError(.fileReadUnknown) }
            }
            // FileHandle.read(upToCount:) on macOS can wait for the full count.
            // Neither side sends another line until a reply has been relayed.
            var chunk = [UInt8](repeating: 0, count: min(limit+1, 16384))
            let count = Darwin.read(file.fileDescriptor, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            pending.append(contentsOf: chunk.prefix(count))
        }
    }
}

// One serial relay owns the optional script. A failed attempt is terminal for
// that snapshot. Only another explicit list can start a fresh child with new pipes.
private final class ChromeAutomation {
    private var child: Process?
    private var input: FileHandle?
    private var replies: HostLines?
    private var stopped = false

    func beginListing() {
        if stopped && child == nil { stopped = false }
    }

    func request(_ bytes: Data, op: String, control: HostPipe) throws -> Data {
        if child == nil, op == "release" { return Data(#"{"done":true}"#.utf8) }
        guard !stopped, !control.stopped else { throw NativeWindows.Failure.changed }
        let deadline = op == "list" ? ContinuousClock.now + .seconds(3) : nil
        do {
            if child == nil {
                guard let script = Bundle.main.url(forResource: "Chrome", withExtension: "js") else {
                    throw NativeWindows.Failure.changed
                }
                let process = Process(), stdin = Pipe(), stdout = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-l", "JavaScript", script.path]
                process.standardInput = stdin
                process.standardOutput = stdout
                process.standardError = FileHandle.nullDevice
                try process.run()
                child = process
                input = stdin.fileHandleForWriting
                replies = HostLines(stdout.fileHandleForReading)
            }
            guard !control.stopped, let input else { throw NativeWindows.Failure.changed }
            try input.write(contentsOf: bytes)
            guard let line = try replies?.next(limit: 4_194_304, control: control, deadline: deadline)
            else { throw NativeWindows.Failure.changed }
            return line
        } catch {
            close()
            throw error
        }
    }

    func close() {
        stopped = true
        try? input?.close() // let Chrome.js restore its windows on EOF
        input = nil
        replies = nil
        guard let child else { return }
        self.child = nil
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
            if child.isRunning { child.terminate() }
        }
    }
}

@MainActor protocol HostInputSink: AnyObject {
    var hoverCursor: String? { get }
    func send(_ request: HostInputRequest, to state: RemoteWindow) -> String?
    func reset()
}

extension HostInputSink {
    var hoverCursor: String? { nil }
}

extension DirectInput: HostInputSink {}

protocol WindowController: AnyObject {
    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data
    func release()
}

extension NativeWindows: WindowController {}

@MainActor final class HostService {
    private static var directInputEnabled: Bool {
        UserDefaults.standard.bool(forKey: "directInputEnabled")
    }

    private enum Route {
        case controller(HostScope.Command)
        case reply(Data)

        static func inputReply(_ error: String?, cursor: String? = nil) throws -> Route {
            var response: [String: Any] = error.map { ["error": $0] } ?? ["done": true]
            if error == nil, let cursor, ["arrow", "hand", "text", "crosshair"].contains(cursor) {
                response["cursor"] = cursor
            }
            return .reply(try JSONSerialization.data(withJSONObject: response))
        }
    }

    @MainActor private final class Peer {
        let input: any HostInputSink
        init(input: any HostInputSink) { self.input = input }

        var scope = HostScope()
        var control: HostPipe?
        var media = [HostPipe]()
        private let log = Logger(subsystem: "io.paneport.app", category: "WindowControl")
        private var lastInputState: String?
        private var inputRevoked = false

        func clear(keepPreviews: Bool = false) {
            inputRevoked = false
            input.reset()
            if keepPreviews { scope.disconnected() } else { scope = HostScope() }
            prune()
        }

        func revokeInput() {
            guard !inputRevoked else { return }
            inputRevoked = true
            input.reset()
        }

        // Validate and deliver in one MainActor turn, on the current control pipe.
        func route(_ line: Data) throws -> Route {
            let enabled = HostService.directInputEnabled
            if scope.directInput && !enabled { revokeInput() }
            do {
                switch try scope.request(line, directInputEnabled: enabled) {
                case let .input(request, state):
                    guard !inputRevoked else { throw HostInputRequest.Rejection.unavailable }
                    let error = input.send(request, to: state)
                    if case .hover = request.action, error == nil {
                        return try .inputReply(nil, cursor: input.hoverCursor)
                    }
                    return try .inputReply(error)
                case .controller(let command):
                    if command.op == "select", command.directInput, inputRevoked {
                        throw HostInputRequest.Rejection.unavailable
                    }
                    if ["list", "select", "release"].contains(command.op) {
                        clear()
                    } else if command.op != "poll" {
                        input.reset()
                        scope.clearPopups()
                        prune()
                    }
                    return .controller(command)
                }
            } catch let error as HostScope.RejectedHover {
                return try .inputReply(error.reason)
            } catch let error as HostInputRequest.Rejection {
                input.reset()
                return try .inputReply(error.rawValue)
            }
        }

        // Report changes only. No titles, identifiers, coordinates or input events.
        func noteInputState(_ states: [RemoteWindow]?) {
            guard let states, !states.isEmpty else { lastInputState = nil; return }
            let current = states.first { $0.viewOnly != true && $0.active == true }.map(PopupLayout.init)
            let status = "active=\(current?.active == true) keyboard=\(current?.keyboard == true) panels=\(current?.popups.count ?? 0) blocked=\(current?.blocked.count ?? 0)"
            guard status != lastInputState else { return }
            lastInputState = status
            log.info("\(status, privacy: .public)")
        }

        func prune() {
            media.removeAll { pipe in
                if let target = pipe.target, scope.permits(target, video: pipe.video),
                   pipe.popup == scope.popups[target] { return false }
                pipe.cancel()
                return true
            }
        }
    }

    private var peers = [String: Peer]()
    private let makeInput: @MainActor () -> any HostInputSink
    private let makeController: @Sendable () -> any WindowController

    init(makeController: @escaping @Sendable () -> any WindowController = { NativeWindows() },
         makeInput: @escaping @MainActor () -> any HostInputSink = { DirectInput() }) {
        self.makeController = makeController
        self.makeInput = makeInput
    }

    // A quick off/on between two polls must also invalidate an existing click.
    func revokeInput() {
        for peer in peers.values { peer.revokeInput() }
    }

    func revoke(peer: String) {
        guard let entry = peers.removeValue(forKey: peer) else { return }
        entry.control?.cancel()
        entry.control = nil
        entry.clear()
    }

    func stop() {
        for key in Array(peers.keys) { revoke(peer: key) }
    }

    func open(peer: String, kind: String, number: UInt32, pid: Int32) throws -> LocalChannel {
        let denied = CocoaError(.fileReadNoPermission)
        guard !peer.isEmpty else { throw denied }
        if kind == "control" {
            guard number == 0, pid == 0 else { throw denied }
            revoke(peer: peer)
            let entry = Peer(input: makeInput())
            let pipe = try HostPipe()
            entry.control = pipe
            peers[peer] = entry
            DispatchQueue.global(qos: .userInitiated).async { [makeController] in
                Self.relay(pipe, entry, makeController())
            }
            return pipe.channel()
        }

        let target = HostWindow(number: number, pid: pid)
        let video = kind == "stream"
        guard (video || kind == "frame"), number > 0, pid > 0, let entry = peers[peer] else { throw denied }
        if entry.control?.stopped == true {
            entry.clear(keepPreviews: true)
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard entry.scope.permits(target, video: video, now: now) else { throw denied }
        let popup = entry.scope.popups[target]
        let mode: Int32
        let parent = popup?.parent ?? target
        let expectedBundle = entry.scope.nativeBundle(parent)
        if let instance = entry.scope.instance(parent) {
            guard WindowInventory.instance(pid: parent.pid) == instance else { throw denied }
        }
        if let bundle = expectedBundle {
            guard NativeWindows.supports(bundle) else { throw denied }
            mode = popup.map { $0.popup.layer == 200 ? 6 : 5 } ?? (video ? 4 : 3)
        } else {
            mode = popup != nil ? 2 : (video ? 1 : 0)
        }
        // A resize may start the replacement before the old transport has shut down.
        entry.media.removeAll { previous in
            guard previous.target == target && previous.video == video else { return false }
            previous.cancel()
            return true
        }
        // The four distinct popup grants should not consume a parent window's still slot.
        let regular = entry.media.filter { $0.video == video && $0.popup == nil }
        guard popup != nil || regular.count < (video ? 2 : 4) else { throw denied }
        let pipe = try HostPipe(target: target, video: video, popup: popup)
        entry.media.append(pipe)
        if popup != nil {
            // A stalled controller must not let a pending screenshot outlive its grant.
            DispatchQueue.global().asyncAfter(deadline: .now() + (entry.scope.popupExpiry - now)) {
                [weak pipe] in pipe?.cancel()
            }
        }
        DispatchQueue.global(qos: .userInteractive).async {
            if !pipe.stopped {
                (expectedBundle ?? "com.google.Chrome").withCString { bundle in
                    paneportCapture(pipe.server.fileDescriptor, number, pid, mode, bundle)
                }
            }
            pipe.cancel()
            DispatchQueue.main.async { entry.media.removeAll { $0 === pipe } }
        }
        return pipe.channel()
    }

    private nonisolated static func relay(_ pipe: HostPipe, _ entry: Peer, _ native: any WindowController) {
        let automation = ChromeAutomation()
        defer {
            pipe.cancel()
            automation.close()
            native.release()
            DispatchQueue.main.async {
                if entry.control === pipe {
                    entry.control = nil
                    entry.clear(keepPreviews: true)
                }
            }
        }
        var requests = HostLines(pipe.server)
        do {
            while let line = try requests.next(limit: HostScope.lineLimit) {
                let route = try DispatchQueue.main.sync {
                    guard entry.control === pipe, !pipe.stopped else { throw CocoaError(.fileReadNoPermission) }
                    return try entry.route(line)
                }
                switch route {
                case .reply(let bytes):
                    try pipe.server.write(contentsOf: bytes + Data([10]))
                case .controller(let command):
                    if command.op == "list" { automation.beginListing() }
                    var bytes = try native.process(command) { line in
                        try automation.request(line, op: command.op, control: pipe)
                    }
                    let reply = try JSONDecoder().decode(ChromeReply.self, from: bytes)
                    let advertise = try DispatchQueue.main.sync {
                        guard entry.control === pipe, !pipe.stopped else { throw CocoaError(.fileReadNoPermission) }
                        var proposed = entry.scope
                        try proposed.receive(command, reply: reply)
                        entry.scope = proposed
                        if reply.error != nil { entry.input.reset() }
                        entry.noteInputState(reply.states)
                        entry.prune()
                        guard proposed.directInput, ["list", "select"].contains(command.op) else { return false }
                        // The host may have disabled input while Chrome was responding.
                        guard directInputEnabled else { throw CocoaError(.fileReadNoPermission) }
                        return true
                    }
                    // Only the host confirms input capabilities. Older direct-input
                    // hosts disconnect on unknown actions, so opt in at selection.
                    if advertise || reply.directInput != nil || reply.hover != nil || reply.cursor != nil {
                        guard var object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        object["directInput"] = advertise ? true : nil
                        object["hover"] = advertise && command.op == "select" ? true : nil
                        object["cursor"] = nil
                        bytes = try JSONSerialization.data(withJSONObject: object)
                    }
                    try pipe.server.write(contentsOf: bytes + Data([10]))
                }
            }
        } catch {
            // Only orderly catalog EOF may preserve a preview grant.
            DispatchQueue.main.sync {
                if entry.control === pipe {
                    entry.clear()
                }
            }
        }
    }
}
