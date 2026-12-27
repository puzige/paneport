import Foundation
import Network

/// A local endpoint, either a window controller, capture reader, or the
/// client side of a socketpair. Closing from either direction cancels the link.
final class LocalChannel: @unchecked Sendable {
    let read: FileHandle
    let write: FileHandle?
    private let lock = NSLock()
    private var onClose: (() -> Void)?

    init(read: FileHandle, write: FileHandle? = nil, onClose: @escaping () -> Void = {}) {
        self.read = read
        self.write = write
        self.onClose = onClose
    }

    func close() {
        lock.lock()
        let done = onClose
        onClose = nil
        lock.unlock()
        guard let done else { return }
        // Wake any reader/writer without making its descriptor reusable until
        // the worker releases its FileHandle. The legacy SSH pipe isn't a socket.
        var files = [read]
        if let write, write !== read { files.append(write) }
        for file in files {
            if shutdown(file.fileDescriptor, SHUT_RDWR) != 0 && errno == ENOTSOCK {
                try? file.close()
            }
        }
        done()
    }

    deinit { close() }

    static func pair(onClose: @escaping () -> Void) throws -> (LocalChannel, LocalChannel) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PeerFailure.transport }
        let handles = fds.map { fd -> FileHandle in
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var flag: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        return (
            LocalChannel(read: handles[0], write: handles[0], onClose: onClose),
            LocalChannel(read: handles[1], write: handles[1])
        )
    }
}

enum PeerFailure: LocalizedError {
    case transport, trust, busy, declined, timeout, identity, permission, screenAccount, malformed, localNetwork
    var errorDescription: String? {
        switch self {
        case .localNetwork: return "请在这台 Mac 的“隐私与安全性 → 本地网络”中允许 Paneport。"
        case .transport: return "无法连接这台 Mac。请检查本地网络权限和对方的共享开关。"
        case .trust: return "设备身份已更改或访问权限已撤销。请核对设备后重新配对。"
        case .busy: return "对方正在使用 Paneport，请稍后再试。"
        case .declined: return "配对已取消或被拒绝。"
        case .timeout: return "连接超时。请检查两台 Mac 的网络后重试。"
        case .identity: return "无法载入本机设备身份。请确认本机已解锁且可访问 Paneport 的本地数据目录。"
        case .permission: return "请在对方 Mac 上确认共享已开启，并检查 Paneport 的录屏和辅助功能权限。"
        case .screenAccount: return "无法获取远端账户。请更新对方的 Paneport，或手动填写地址和账户连接屏幕。"
        case .malformed: return "无法识别对方的响应。请确认两台 Mac 使用同一版本的 Paneport。"
        }
    }
}

/// The only messages allowed before both sides have established trust are
/// the pair request, the name exchange and the user's replies. Never send the
/// comparison code, a screen-sharing credential, or a script on this channel.
struct PeerMessage: Codable {
    var version = 1
    let op: String
    var name: String?
    var user: String?
    var number: UInt32?
    var pid: Int32?
    var screen: Bool?
}

@MainActor final class PeerLink {
    let id = UUID()
    let inbound: Bool
    let connection: NWConnection
    private(set) var peerID: String?
    private(set) var code = ""
    private(set) var closed = false
    var finished: (() -> Void)?
    var awaitingPermission: (() -> Void)?
    var deadlineError: PeerFailure = .transport
    private var starting: CheckedContinuation<Void, Error>?
    private var channel: LocalChannel?
    private var timer: Task<Void, Never>?
    private static let io = DispatchQueue(
        label: "io.paneport.network", qos: .userInitiated, attributes: .concurrent)

    init(_ connection: NWConnection, inbound: Bool = false) {
        self.connection = connection
        self.inbound = inbound
    }

    var address: String? {
        guard case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint,
            case let .ipv4(address) = host
        else { return nil }
        return address.debugDescription.split(separator: "%").first.map(String.init)
    }

    func arm(_ seconds: UInt64) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            if self?.deadlineError != .localNetwork { self?.deadlineError = .timeout }
            self?.close()
        }
    }

    func start() async throws {
        guard !closed else { throw PeerFailure.transport }
        arm(12)
        try await withCheckedThrowingContinuation { continuation in
            starting = continuation
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.update(state) }
            }
            connection.start(queue: Self.io)
        }
    }

    private func update(_ state: NWConnection.State) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard let starting else { return }
            deadlineError = .transport
            guard let peer = PeerIdentity.peer(connection) else {
                close()
                return
            }
            peerID = peer.fingerprint
            code = peer.code
            self.starting = nil
            starting.resume()
        case .failed, .cancelled: close()
        case .waiting:
            // The first local access may enter .waiting while macOS is still
            // showing the consent prompt. Keep this exact operation alive.
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied,
                deadlineError != .localNetwork {
                deadlineError = .localNetwork
                if let awaitingPermission {
                    arm(45)
                    awaitingPermission()
                }
            }
        default: break
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        starting?.resume(throwing: deadlineError)
        starting = nil
        channel?.close()
        channel = nil
        let done = finished
        finished = nil
        done?()
    }

    func send(_ message: PeerMessage) async throws {
        guard !closed else { throw deadlineError }
        let data = try JSONEncoder().encode(message)
        guard data.count <= 2048 else { throw PeerFailure.malformed }
        let packet = Data([UInt8(data.count >> 8), UInt8(data.count & 255)]) + data
        try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, Error>) in
            connection.send(
                content: packet,
                completion: .contentProcessed { error in
                    if error != nil { wait.resume(throwing: PeerFailure.transport) } else { wait.resume() }
                })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        guard !closed else { throw deadlineError }
        return try await withCheckedThrowingContinuation { wait in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { bytes, _, _, error in
                guard error == nil, let bytes, bytes.count == count else {
                    wait.resume(throwing: PeerFailure.transport)
                    return
                }
                wait.resume(returning: bytes)
            }
        }
    }

    func receive() async throws -> PeerMessage {
        let count = try await read(2).reduce(0) { $0 << 8 | Int($1) }
        guard (1...2048).contains(count) else { throw PeerFailure.malformed }
        let bytes = try await read(count)
        guard !closed, let message = try? JSONDecoder().decode(PeerMessage.self, from: bytes),
            message.version == 1
        else { throw PeerFailure.malformed }
        switch message.op {
        case "denied": throw PeerFailure.trust
        case "busy": throw PeerFailure.busy
        case "reject": throw PeerFailure.declined
        case "permission": throw PeerFailure.permission
        default: return message
        }
    }

    /// After acceptance the link carries only one type of data. File handles
    /// keep the original decoder off the UI thread with bounded backpressure.
    func relay(_ local: LocalChannel) {
        guard !closed else {
            local.close()
            return
        }
        timer?.cancel()
        channel = local
        let end: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.close() }
        }
        Self.receiveBytes(connection, local, end)
        DispatchQueue.global(qos: .userInitiated).async { [connection] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = Darwin.read(local.read.fileDescriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count < 0 {
                    end()
                    return
                }
                // TLS close_notify may wait for the reader to close its half.
                // A zero length ends the stream independently of TCP shutdown.
                var size = UInt32(count).bigEndian
                var data = withUnsafeBytes(of: &size) { Data($0) }
                data.append(buffer, count: count)
                let sent = DispatchSemaphore(value: 0)
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if error != nil { end() }
                        sent.signal()
                    })
                guard sent.wait(timeout: .now() + 12) == .success else {
                    end()
                    return
                }
                if count == 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: end)
                    return
                }
            }
        }
    }

    nonisolated private static func receiveBytes(
        _ connection: NWConnection, _ local: LocalChannel,
        _ end: @escaping @Sendable () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
            guard error == nil, let header, header.count == 4 else {
                end()
                return
            }
            let count = header.reduce(0) { $0 << 8 | Int($1) }
            guard (1...65536).contains(count), let target = local.write else {
                end()
                return
            }
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { bytes, _, done, error in
                guard error == nil, let bytes, bytes.count == count else {
                    end()
                    return
                }
                // Backpressure stays local to this one stream.
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try target.write(contentsOf: bytes) } catch {
                        end()
                        return
                    }
                    if done { end() } else { receiveBytes(connection, local, end) }
                }
            }
        }
    }
}
