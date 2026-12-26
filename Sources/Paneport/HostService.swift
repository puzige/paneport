import Foundation
import Darwin
import os

/// A peer knows Chrome script IDs from a catalog, but the capture APIs use
/// WindowServer IDs. Only replies from the bundled controller bind the two.
struct HostWindow: Hashable {
    let number: UInt32
    let pid: Int32
}

struct HostScope {
    private var catalog = Set<String>()
    private var previews = Set<HostWindow>()
    private var expires: TimeInterval = 0
    private var selected = [String: HostWindow]()

    func permits(_ window: HostWindow, video: Bool,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        selected.values.contains(window) || (!video && now < expires && previews.contains(window))
    }

    struct Request {
        let bytes: Data
        let op: String
        let ids: [String]
    }

    // Re-encode after validation. Never pass peer bytes to osascript as code
    // or copy a second JSON value into the controller's input stream.
    func request(_ line: Data) throws -> Request {
        let denied = CocoaError(.fileReadNoPermission)
        guard line.count <= 1024,
              let fields = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              let op = fields["op"] as? String else { throw denied }
        func integer(_ name: String, in range: ClosedRange<Int>) -> Bool {
            guard let n = fields[name] as? NSNumber,
                  CFGetTypeID(n) != CFBooleanGetTypeID(), let value = Int(n.stringValue)
            else { return false }
            return range.contains(value)
        }
        var keys: Set<String> = ["op"]
        var ids = Array(selected.keys)
        switch op {
        case "list", "release":
            ids.removeAll()
        case "select":
            keys.formUnion(["ids", "width", "height"])
            guard selected.isEmpty, let chosen = fields["ids"] as? [String],
                  (1...2).contains(chosen.count), Set(chosen).count == chosen.count,
                  chosen.allSatisfy(catalog.contains),
                  integer("width", in: 320...16384), integer("height", in: 240...16384)
            else { throw denied }
            ids = chosen
        case "poll":
            guard !selected.isEmpty else { throw denied }
        case "focus", "drop", "size", "pan":
            keys.insert("id")
            guard let id = fields["id"] as? String, selected[id] != nil else { throw denied }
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
        return Request(bytes: bytes, op: op, ids: ids)
    }

    mutating func receive(_ command: Request, reply: ChromeReply,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        let previous = selected
        self = HostScope()
        guard reply.error == nil, command.op != "release" else { return }
        if command.op == "list" {
            guard let items = reply.items else { throw invalid }
            for item in items {
                guard !item.id.isEmpty, item.id.utf8.count <= 32,
                      item.id.utf8.allSatisfy({ (48...57).contains($0) }),
                      catalog.insert(item.id).inserted else { throw invalid }
                // Ambiguous and private windows are excluded by Chrome.js.
                guard let number = item.number, let pid = item.pid else { continue }
                guard number > 0, pid > 0,
                      previews.insert(HostWindow(number: number, pid: pid)).inserted else { throw invalid }
            }
            expires = now + 90
        } else {
            guard let states = reply.states, states.count == command.ids.count,
                  Set(states.map(\.id)) == Set(command.ids),
                  Set(states.map(\.number)).count == states.count else { throw invalid }
            for state in states {
                let target = HostWindow(number: state.number, pid: state.pid)
                guard state.number > 0, state.pid > 0, state.box.valid,
                      command.op == "select" || previous[state.id] == target else { throw invalid }
                selected[state.id] = target
            }
        }
    }

    // Browsing closes the list channel before reading the preview frames.
    mutating func disconnected() {
        catalog.removeAll()
        selected.removeAll()
    }
}

private final class HostPipe: Sendable {
    let server: FileHandle
    let reader: FileHandle
    let writer: FileHandle?
    let target: HostWindow?
    let video: Bool
    private let child: Process?
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var stopped: Bool { cancelled.withLock { $0 } }

    init(target: HostWindow? = nil, video: Bool = false, child: Process? = nil) throws {
        self.child = child
        self.target = target
        self.video = video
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
        // Even a controller blocked on an Apple Event must stop after revocation.
        if let child {
            DispatchQueue.global().asyncAfter(deadline: .now()+4) {
                if child.isRunning { child.terminate() }
            }
        }
    }

    func channel() -> LocalChannel {
        LocalChannel(read: reader, write: writer, onClose: { [weak self] in self?.cancel() })
    }
}

private struct HostLines {
    let file: FileHandle
    private var pending = Data()
    init(_ file: FileHandle) { self.file = file }

    mutating func next(limit: Int) throws -> Data? {
        while true {
            if let end = pending.firstIndex(of: 10) {
                let line = pending[..<end]
                guard line.count <= limit else { throw CocoaError(.fileReadTooLarge) }
                pending.removeSubrange(...end)
                return Data(line)
            }
            guard pending.count <= limit else { throw CocoaError(.fileReadTooLarge) }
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

@MainActor final class HostService {
    @MainActor private final class Peer {
        var scope = HostScope()
        var control: HostPipe?
        var media = [HostPipe]()

        func prune() {
            media.removeAll { pipe in
                if let target = pipe.target, scope.permits(target, video: pipe.video) { return false }
                pipe.cancel()
                return true
            }
        }
    }

    private var peers = [String: Peer]()

    func revoke(peer: String) {
        guard let entry = peers.removeValue(forKey: peer) else { return }
        entry.control?.cancel()
        entry.control = nil
        entry.scope = HostScope()
        entry.prune()
    }

    func stop() {
        for key in Array(peers.keys) { revoke(peer: key) }
    }

    func open(peer: String, kind: String, number: UInt32, pid: Int32) throws -> LocalChannel {
        let denied = CocoaError(.fileReadNoPermission)
        guard !peer.isEmpty else { throw denied }
        if kind == "control" {
            guard number == 0, pid == 0,
                  let script = Bundle.main.url(forResource: "Chrome", withExtension: "js") else { throw denied }
            revoke(peer: peer)
            let entry = Peer()
            let child = Process(), input = Pipe(), output = Pipe()
            let pipe = try HostPipe(child: child)
            child.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            child.arguments = ["-l", "JavaScript", script.path]
            child.standardInput = input
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            try child.run()
            entry.control = pipe
            peers[peer] = entry
            DispatchQueue.global(qos: .userInitiated).async {
                Self.relay(pipe, input.fileHandleForWriting, output.fileHandleForReading, entry)
            }
            return pipe.channel()
        }

        let target = HostWindow(number: number, pid: pid)
        let video = kind == "stream"
        guard (video || kind == "frame"), number > 0, pid > 0, let entry = peers[peer] else { throw denied }
        if entry.control?.stopped == true {
            entry.scope.disconnected()
            entry.prune()
        }
        guard entry.scope.permits(target, video: video) else { throw denied }
        // A resize may start the replacement before the old transport has shut down.
        entry.media.removeAll { previous in
            guard previous.target == target && previous.video == video else { return false }
            previous.cancel()
            return true
        }
        guard entry.media.filter({ $0.video == video }).count < (video ? 2 : 4) else { throw denied }
        let pipe = try HostPipe(target: target, video: video)
        entry.media.append(pipe)
        DispatchQueue.global(qos: .userInteractive).async {
            if !pipe.stopped { paneportCapture(pipe.server.fileDescriptor, number, pid, video ? 1 : 0) }
            pipe.cancel()
            DispatchQueue.main.async { entry.media.removeAll { $0 === pipe } }
        }
        return pipe.channel()
    }

    private nonisolated static func relay(_ pipe: HostPipe, _ input: FileHandle,
                                           _ output: FileHandle, _ entry: Peer) {
        defer {
            pipe.cancel()
            try? input.close() // allow Chrome.js to restore geometry on EOF
            DispatchQueue.main.async {
                if entry.control === pipe {
                    entry.control = nil
                    entry.scope.disconnected()
                    entry.prune()
                }
            }
        }
        var requests = HostLines(pipe.server), replies = HostLines(output)
        do {
            while let line = try requests.next(limit: 1024) {
                let command = try DispatchQueue.main.sync {
                    guard entry.control === pipe, !pipe.stopped else { throw CocoaError(.fileReadNoPermission) }
                    let command = try entry.scope.request(line)
                    if ["list", "select", "release"].contains(command.op) {
                        entry.scope = HostScope()
                        entry.prune()
                    }
                    return command
                }
                try input.write(contentsOf: command.bytes)
                guard let bytes = try replies.next(limit: 4_194_304) else { return }
                let reply = try JSONDecoder().decode(ChromeReply.self, from: bytes)
                try DispatchQueue.main.sync {
                    guard entry.control === pipe, !pipe.stopped else { throw CocoaError(.fileReadNoPermission) }
                    var proposed = entry.scope
                    try proposed.receive(command, reply: reply)
                    entry.scope = proposed
                    entry.prune()
                }
                try pipe.server.write(contentsOf: bytes + Data([10]))
            }
        } catch {
            // Only orderly catalog EOF may preserve a preview grant.
            DispatchQueue.main.sync {
                if entry.control === pipe {
                    entry.scope = HostScope()
                    entry.prune()
                }
            }
        }
    }
}
