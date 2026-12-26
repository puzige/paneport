import Cocoa
import MetalKit
import rootshellVNC

/// One high-performance session. Present its desktop or use its input with window feeds.
@MainActor final class Session: NSObject, NSWindowDelegate {
    var onDesktop: ((DesktopView) -> Void)?
    var onStatus: ((String) -> Void)?
    var onList: (([Item]) -> Void)?
    var onMirrors: (([Item]) -> Void)?
    var onError: ((String) -> Void)?
    var onNotice: ((String) -> Void)?

    private struct Mirror {
        let item: Item
        let window: MirrorWindow
        let board: Board
    }

    private enum Output { case windows, desktop, openingWindows }
    private var output: Output = .windows
    private var desktopView: DesktopView?
    private var receivedFrame = false
    private var endpoint: Endpoint?
    private var engine: VNCSession?
    private var connectionTask: Task<Void, Never>?
    private var timer: Timer?
    private var channel: Chrome?
    private var deadline = Date.distantFuture
    private var items = [Item]()
    private var mirrors = [Mirror]()
    private var lastPoll = Date.distantPast
    private var lastConfirmation = Date.distantPast
    private var refreshRequested = false
    private var pendingNotice: String?
    private var adjusting = false
    private var switching = false
    private var focusID: String?
    private var resizing: String?
    private var dropping: String?

    func connect(_ destination: Endpoint, password: String, desktop: Bool = false) {
        disconnect()
        guard destination.valid, !password.isEmpty else {
            onError?("请输入主机、用户名和密码。")
            return
        }
        output = desktop ? .desktop : .windows
        endpoint = destination
        var config = VNCConfiguration(enableHighPerformanceMode: true, displaySizingMode: .matchClient,
                                      enableRemoteAudio: false, remoteSystem: .mac,
                                      reconnectionPolicy: .init(isEnabled: false))
        config.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
        let session = VNCSession(configuration: config)
        engine = session
        let credentials = VNCCredentials(host: destination.host, password: password, username: destination.user)
        deadline = Date().addingTimeInterval(35)
        let pulse = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = pulse
        RunLoop.main.add(pulse, forMode: .common)
        connectionTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await session.connect(credentials: credentials)
                if Task.isCancelled { session.disconnect() }
            } catch {
                if self?.engine === session { self?.end("连接失败，请检查网络、屏幕共享和登录信息。") }
            }
        }
        onStatus?("正在连接屏幕共享…")
    }

    func disconnect() {
        timer?.invalidate()
        timer = nil
        connectionTask?.cancel()
        connectionTask = nil
        desktopView?.stop()
        desktopView = nil
        output = .windows
        receivedFrame = false
        resetMirrors()
        channel?.stop()
        channel = nil
        engine?.disconnect()
        engine = nil
        endpoint = nil
        items.removeAll()
        refreshRequested = false
        pendingNotice = nil
        deadline = .distantFuture
    }

    private func end(_ message: String) {
        disconnect()
        onError?(message)
    }

    private func resetMirrors() {
        let old = mirrors
        mirrors = []
        for mirror in old {
            mirror.window.delegate = nil
            mirror.board.stop()
            mirror.window.orderOut(nil)
        }
        adjusting = false
        switching = false
        dropping = nil
        focusID = nil
        resizing = nil
        lastConfirmation = .distantPast
        if !old.isEmpty { onMirrors?([]) }
    }

    func showDesktop() {
        guard receivedFrame, output == .windows, engine != nil else { return }
        output = .desktop
        refreshRequested = false
        pendingNotice = nil
        resetMirrors()
        items.removeAll()
        onStatus?("正在恢复远端窗口布局…")
        tick()
    }

    func showWindows() {
        guard desktopView != nil, output == .desktop else { return }
        desktopView?.stop()
        desktopView = nil
        output = .openingWindows
        tick()
    }

    private func windowChannelFailed(_ message: String) {
        // A failed attempt to list windows must not cost the user a second login.
        guard output == .openingWindows else { end(message); return }
        channel?.stop()
        channel = nil
        output = .desktop
        refreshRequested = false
        pendingNotice = message
        tick()
    }

    private func presentDesktop(_ session: VNCSession) {
        guard desktopView == nil else { return }
        if let ch = channel {
            // Wait for the previous command, then require remote acknowledgement
            // before showing the desktop. EOF alone restores geometry asynchronously.
            guard !ch.busy else { return }
            ch.send(["op": "release"]) { [weak self, weak ch] reply in
                guard let self, let ch, self.channel === ch, self.output == .desktop else { return }
                guard reply.done == true, reply.error == nil else {
                    self.end("无法确认远端窗口已释放，请重新连接。")
                    return
                }
                ch.stop()
                self.channel = nil
            }
            return
        }
        guard let view = DesktopView(session: session) else {
            end("无法显示远端桌面，请重新连接。")
            return
        }
        desktopView = view
        onDesktop?(view)
        if let message = pendingNotice {
            pendingNotice = nil
            onNotice?(message)
        }
    }

    // Refresh doubles as "choose other windows". The remote list command
    // releases any current placement before reading the available windows.
    func refresh() {
        guard output != .desktop, let ch = channel else { return }
        refreshRequested = true
        resetMirrors()
        items.removeAll()
        guard !ch.busy else { return }
        refreshRequested = false
        onStatus?("正在获取 Chrome 窗口…")
        ch.send(["op": "list"]) { [weak self] reply in
            guard let self, self.output != .desktop, !self.refreshRequested else { return }
            guard let items = reply.items, reply.error == nil else {
                self.windowChannelFailed("无法读取 Chrome 窗口，请检查远端的自动化权限。")
                return
            }
            self.output = .windows
            self.items = items
            let notice = self.pendingNotice
            self.pendingNotice = nil
            self.onList?(items)
            if let notice { self.onNotice?(notice) }
        }
    }

    func open(ids: [String]) {
        guard output == .windows, let ch = channel, !ch.busy, mirrors.isEmpty, !refreshRequested else {
            onNotice?("请先返回窗口列表再选择。")
            return
        }
        guard (1...2).contains(ids.count), Set(ids).count == ids.count else {
            onNotice?("请选择一个或两个不同的窗口。")
            return
        }
        let selected = ids.compactMap { id in items.first { $0.id == id } }
        guard selected.count == ids.count else {
            mappingFailed("窗口已变化，请重新选择。")
            return
        }
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main, screen.backingScaleFactor == 2 else {
            onNotice?("请将窗口移到 Retina 显示器后重试。")
            return
        }
        let area = screen.visibleFrame
        onStatus?("正在打开所选窗口…")
        ch.send(["op": "select", "ids": ids, "width": Int(area.width), "height": Int(area.height)]) {
            [weak self] reply in
            guard let self, self.output == .windows, !self.refreshRequested, let session = self.engine, let endpoint = self.endpoint else { return }
            guard let states = reply.states, states.map({ $0.id }) == ids,
                  Set(states.map({ $0.number })).count == ids.count,
                  states.allSatisfy({ $0.number > 0 && $0.pid > 0 && $0.box.valid }) else {
                self.mappingFailed("无法定位所选窗口，请确认 Chrome 窗口可见后重试。")
                return
            }
            self.adjusting = true
            for (item, state) in zip(selected, states) {
                guard let board = Board(state: state, owner: self, session: session, endpoint: endpoint) else {
                    self.mappingFailed("无法启动 Metal 显示，请重新打开应用。")
                    return
                }
                let size = state.box.rect.size
                let x = states.count == 1 ? area.midX - size.width/2 :
                    (self.mirrors.isEmpty ? area.minX : area.maxX - size.width)
                let frame = NSRect(x: round(x), y: round(area.midY-size.height/2), width: size.width, height: size.height)
                let window = MirrorWindow(contentRect: frame, styleMask: [.borderless, .miniaturizable],
                                          backing: .buffered, defer: false, screen: screen)
                window.setFrame(frame, display: false)
                window.title = item.title.isEmpty ? "Chrome" : item.title
                window.contentView = board
                window.isOpaque = false
                window.backgroundColor = .clear
                window.hasShadow = true
                window.isReleasedWhenClosed = false
                window.acceptsMouseMovedEvents = true
                window.minSize = NSSize(width: 540, height: 340)
                window.maxSize = NSSize(width: 2048, height: states.count == 2 ? 956 : 960)
                window.delegate = self
                window.makeFirstResponder(board)
                self.mirrors.append(Mirror(item: item, window: window, board: board))
            }
            for mirror in self.mirrors.reversed() { mirror.window.orderFront(nil) }
            self.mirrors.first?.window.makeKeyAndOrderFront(nil)
            self.adjusting = false
            if self.apply(reply) { self.onMirrors?(selected) }
        }
    }

    func reveal(id: String) {
        guard let mirror = mirrors.first(where: { $0.item.id == id }) else { return }
        NSApp.activate()
        if mirror.window.isMiniaturized { mirror.window.deminiaturize(nil) }
        mirror.window.makeKeyAndOrderFront(nil)
        mirror.window.makeFirstResponder(mirror.board)
        requestFocus(mirror.board)
    }

    func close(id: String) {
        mirrors.first(where: { $0.item.id == id })?.window.close()
    }

    func switchInput() {
        if let desktopView { desktopView.switchRemoteInputSource(nil); return }
        guard let target = mirrors.first(where: { $0.board.canSend }) else {
            onNotice?("请先激活一个远端窗口。")
            return
        }
        target.board.switchRemoteInputSource(nil)
    }

    func mappingFailed(_ message: String) {
        guard output == .windows else { return }
        pendingNotice = message
        refresh()
    }

    func allowsInput(_ board: Board) -> Bool {
        !switching && dropping == nil && resizing == nil && !refreshRequested &&
        engine?.connectionState.isConnected == true && engine?.isHighPerformanceMode == true &&
        Date().timeIntervalSince(lastConfirmation) < 0.6 && mirrors.contains { $0.board === board }
    }

    func requestFocus(_ board: Board) {
        guard !adjusting, dropping == nil, mirrors.contains(where: { $0.board === board }) else { return }
        if switching || !board.remoteFocus || Date().timeIntervalSince(lastConfirmation) >= 0.6 {
            focusID = board.remoteID
            switching = true
        }
    }

    private func tick() {
        guard let session = engine, let endpoint else { return }
        if Date() > deadline {
            end("未收到高性能画面，请断开其他屏幕共享连接后重试。")
            return
        }
        guard session.connectionState.isConnected, session.isHighPerformanceMode,
              let frame = session.videoBandRenderer.latestComposedFrame,
              CVPixelBufferGetWidth(frame) == 3840, CVPixelBufferGetHeight(frame) == 2160 else {
            if receivedFrame { end("高性能连接中断或显示尺寸改变，请重新连接。") }
            return
        }
        receivedFrame = true
        deadline = .distantFuture
        if let ch = channel, ch.busy {
            if Date().timeIntervalSince(ch.sent) > 8 {
                windowChannelFailed("窗口操作超时，请检查远端 Chrome 的自动化权限及网络连接。")
            }
            return
        }
        if output == .desktop {
            presentDesktop(session)
            return
        }
        guard let ch = channel else {
            let ch = Chrome(endpoint: endpoint)
            channel = ch
            ch.onEnd = { [weak self, weak ch] in
                guard let self, let ch, self.channel === ch else { return }
                self.windowChannelFailed("窗口连接已中断，请确认对方仍在共享后重试。")
            }
            do { try ch.start(); refresh() }
            catch { windowChannelFailed("无法启动窗口连接，请重新选择设备。") }
            return
        }
        for mirror in mirrors { mirror.board.startIfNeeded() }
        if refreshRequested { refresh(); return }
        guard !mirrors.isEmpty else { return }

        // Only one operation may be outstanding. Geometry and focus changes
        // coalesce while the previous command is in flight.
        if let id = dropping {
            dropping = nil
            ch.send(["op": "drop", "id": id]) { [weak self] reply in
                guard let self else { return }
                self.switching = false
                guard self.apply(reply), let first = self.mirrors.first else { return }
                first.window.maxSize = NSSize(width: 2048, height: 960)
                if !first.window.isMiniaturized { first.window.makeKeyAndOrderFront(nil) }
            }
        } else if let id = focusID {
            focusID = nil
            switching = true
            ch.send(["op": "focus", "id": id]) { [weak self] reply in
                guard let self else { return }
                self.switching = self.focusID != nil
                self.apply(reply)
            }
        } else if let board = mirrors.first(where: { $0.board.desired != nil })?.board, let size = board.desired {
            board.desired = nil
            resizing = board.remoteID
            ch.send(["op": "size", "id": board.remoteID, "width": Int(size.width), "height": Int(size.height)]) {
                [weak self] reply in
                self?.resizing = nil
                self?.apply(reply)
            }
        } else if let board = mirrors.first(where: { $0.board.offset != nil })?.board, let x = board.offset {
            board.offset = nil
            resizing = board.remoteID
            ch.send(["op": "pan", "id": board.remoteID, "x": x]) { [weak self] reply in
                self?.resizing = nil
                self?.apply(reply)
            }
        } else if Date().timeIntervalSince(lastPoll) > 0.14 {
            lastPoll = Date()
            ch.send(["op": "poll"]) { [weak self] reply in self?.apply(reply) }
        }
    }

    @discardableResult private func apply(_ reply: ChromeReply) -> Bool {
        guard !mirrors.isEmpty, dropping == nil, !refreshRequested else { return false }
        guard let states = reply.states, states.count == mirrors.count else {
            mappingFailed("窗口已不可用，请重新选择。")
            return false
        }
        for (mirror, state) in zip(mirrors, states) {
            let board = mirror.board, window = mirror.window
            guard state.id == board.remoteID, state.number == board.number, state.pid == board.pid, state.box.valid else {
                mappingFailed("窗口位置或身份已变化，请重新选择。")
                return false
            }
            guard window.backingScaleFactor == 2 else {
                mappingFailed("请在 Retina 显示器上打开窗口。")
                return false
            }
            board.configure(state)
            if board.desired == nil, board.localAction == 0, board.bounds.size != board.box.size {
                adjusting = true
                let frame = NSRect(x: window.frame.minX, y: window.frame.maxY-board.box.height,
                                   width: board.box.width, height: board.box.height)
                window.setFrame(frame, display: true)
                adjusting = false
            }
            board.drawableSize = CGSize(width: board.bounds.width*2, height: board.bounds.height*2)
        }
        lastConfirmation = channel?.sent ?? .distantPast
        return true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let window = notification.object as? MirrorWindow, let board = window.contentView as? Board {
            requestFocus(board)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? MirrorWindow, let board = window.contentView as? Board else { return }
        board.releaseButtons()
        board.localAction = 0
    }

    func windowDidMove(_ notification: Notification) {
        guard !adjusting, let window = notification.object as? MirrorWindow, let board = window.contentView as? Board,
              let screen = window.screen, window.frame.width > 1920 else { return }
        let x = Int(max(1920-window.frame.width, min(0,window.frame.minX-screen.frame.minX)).rounded())
        if x != Int(board.box.minX) || resizing == board.remoteID { board.offset = x }
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? MirrorWindow, let board = window.contentView as? Board else { return }
        board.drawableSize = CGSize(width: board.bounds.width*2, height: board.bounds.height*2)
        if !adjusting {
            board.desired = board.bounds.size
            board.offset = nil
            windowDidMove(notification)
        }
        if let pixel = board.last { board.show(pixel, redraw: true) }
        window.invalidateShadow()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? MirrorWindow,
              let index = mirrors.firstIndex(where: { $0.window === window }) else { return }
        guard mirrors.count == 2 else { refresh(); return }
        let removed = mirrors.remove(at: index)
        removed.board.stop()
        removed.window.delegate = nil
        dropping = removed.item.id
        switching = true
        focusID = nil
        onMirrors?(mirrors.map { $0.item })
    }
}
