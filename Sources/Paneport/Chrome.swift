import Cocoa

struct Item: Identifiable, Decodable, Hashable {
    let id: String
    let title: String
    let width: Int
    let height: Int
    let number: UInt32?
    let pid: Int32?

    init(id: String, title: String, width: Int, height: Int, number: UInt32? = nil, pid: Int32? = nil) {
        self.id = id
        self.title = title
        self.width = width
        self.height = height
        self.number = number
        self.pid = pid
    }
}

struct RemoteBox: Decodable {
    let x, y, width, height: Int
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    var valid: Bool {
        (540...2048).contains(width) && (340...960).contains(height) &&
            (min(0, 1920 - width)...max(0, 1920 - width)).contains(x) &&
            (0...(1080 - height)).contains(y)
    }
}

struct RemoteWindow: Decodable {
    let id: String
    let box: RemoteBox
    let clear, focus: Bool
    let number: UInt32
    let pid: Int32
}

struct ChromeReply: Decodable {
    let states: [RemoteWindow]?
    let items: [Item]?
    let error: String?
}

/// One command in flight per SSH connection. The remote script owns only the
/// windows selected through this connection and releases them on EOF.
@MainActor final class Chrome {
    var onEnd: (() -> Void)?
    private(set) var sent = Date.distantPast
    var busy: Bool { pending != nil }

    private let endpoint: Endpoint
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostics = Pipe()
    private(set) var hint: String?
    private(set) var networkFailure = false
    private var buffer = Data()
    private var pending: ((ChromeReply) -> Void)?

    init(endpoint: Endpoint) { self.endpoint = endpoint }

    func start() throws {
        guard endpoint.valid else { throw URLError(.badURL) }
        // A dropped SSH connection must surface through onEnd, not SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        guard let url = Bundle.main.url(forResource: "Chrome", withExtension: "js") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = try Data(contentsOf: url)
        let command = """
        set -eu
        f=$(mktemp)
        trap 'rm -f "$f"' EXIT
        dd bs=1 count=\(source.count) 2>/dev/null >"$f"
        /usr/bin/osascript -l JavaScript "$f"
        """
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = endpoint.sshArguments + [command]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try process.run()
        diagnostics.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil; return }
            // Do not surface remote stderr, which may contain sensitive data.
            let message = String(decoding:bytes.prefix(4096),as:UTF8.self).lowercased()
            let hint: String
            let networkFailure = message.contains("resolve hostname") || message.contains("no route") ||
                message.contains("operation not permitted") || message.contains("network is unreachable")
            if message.contains("host key") || message.contains("identification has changed") {
                hint = "请在终端核对远端 Mac 的 SSH 主机指纹后重试。"
            } else if message.contains("permission denied") || message.contains("publickey") {
                hint = "SSH 认证失败，请检查账户和本机的 SSH 密钥。"
            } else if networkFailure {
                hint = "无法访问此 Mac。请核对地址，并允许 Paneport 访问本地网络。"
            } else if message.contains("refused") || message.contains("timed out") {
                hint = "请检查远端 Mac 是否在线并已开启远程登录。"
            } else if message.contains("osascript") || message.contains("execution error") {
                hint = "远端脚本执行失败，请检查 Chrome 的自动化权限。"
            } else { return }
            DispatchQueue.main.async {
                self?.hint = hint
                self?.networkFailure = networkFailure
            }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { self?.receive(bytes) }
        }
        do { try input.fileHandleForWriting.write(contentsOf: source) }
        catch {
            stop()
            throw error
        }
    }

    private func receive(_ bytes: Data) {
        if bytes.isEmpty {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.12) { [weak self] in self?.finish() }
            return
        }
        guard buffer.count + bytes.count <= 4_194_304 else {
            finish()
            return
        }
        buffer.append(bytes)
        guard let end = buffer.firstIndex(of: 10) else { return }
        guard let callback = pending,
              let reply = try? JSONDecoder().decode(ChromeReply.self, from: buffer[..<end]) else {
            hint = "无法解析远端窗口列表，请检查 Chrome 版本和 SSH 登录脚本。"
            finish()
            return
        }
        buffer.removeSubrange(...end)
        pending = nil
        callback(reply)
    }

    func send(_ command: [String: Any], _ callback: @escaping (ChromeReply) -> Void) {
        guard !busy, process.isRunning else { finish(); return }
        pending = callback
        sent = Date()
        do {
            let data = try JSONSerialization.data(withJSONObject: command)
            try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
        } catch {
            finish()
        }
    }

    private func finish() {
        let ended = onEnd
        stop()
        ended?()
    }

    func stop() {
        onEnd = nil
        pending = nil
        try? input.fileHandleForWriting.close()
        // Let JXA's finally block restore geometry before ending a stalled SSH.
        guard process.isRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [process] in
            if process.isRunning { process.terminate() }
        }
    }
}
