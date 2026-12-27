import Cocoa
import MetalKit
import rootshellVNC

typealias MirrorInput = HostInputRequest.Action

extension MirrorInput {
    // Captured pixels fill the local content view. Window input takes points
    // relative to its top left, even when a smaller screen scales that view.
    static func contentPoint(_ point: CGPoint, in bounds: CGRect, size: CGSize) -> CGPoint? {
        guard bounds.contains(point), !bounds.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let x = floor((point.x - bounds.minX) * size.width / bounds.width)
        let y = floor((point.y - bounds.minY) * size.height / bounds.height)
        guard x >= 0, x < size.width, y >= 0, y < size.height else { return nil }
        return CGPoint(x: x, y: y)
    }

    func command(id: String, number: UInt32, box: CGRect, nativeInput: Bool = false) -> [String: Any]? {
        var command: [String: Any]
        switch self {
        case let .click(x, y, button, count, mods):
            guard button == 0, mods & 2 == 0 else { return nil }
            command = ["kind": "click", "x": x, "y": y, "button": button, "count": count, "mods": mods]
        case let .hover(x, y):
            command = ["kind": "hover", "x": x, "y": y]
        case let .scroll(x, y, dx, dy):
            guard nativeInput, dx != 0 || dy != 0,
                  (-2048...2048).contains(dx), (-2048...2048).contains(dy),
                  CGRect(origin: .zero, size: box.size).contains(CGPoint(x: x, y: y)) else { return nil }
            command = ["kind": "scroll", "x": x, "y": y, "dx": dx, "dy": dy]
        case let .key(code, mods):
            command = ["kind": "key", "code": code, "mods": mods]
        case let .text(text):
            command = ["kind": "text", "text": text]
        }
        command["op"] = "input"
        command["id"] = id
        command["number"] = number
        command["box"] = ["x": Int(box.minX), "y": Int(box.minY),
                          "width": Int(box.width), "height": Int(box.height)]
        return command
    }
}

/// One high-performance session. Present its desktop or use its input with window feeds.
@MainActor final class Session: NSObject, NSWindowDelegate {
    var onDesktop: ((DesktopView) -> Void)?
    var onFirstVideo: ((Int) -> Void)?
    private var startedAt: TimeInterval = 0
    var onStatus: ((String) -> Void)?
    var onList: (([Item]) -> Void)?
    var onMirrors: (([Item]) -> Void)?
    var onError: ((String) -> Void)?
    var onAuthenticationFailure: (() -> Void)?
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
    private var firstFrame: (() -> Void)?
    private var endpoint: Endpoint?
    private var engine: VNCSession?
    private var connectionTask: Task<Void, Never>?
    private var timer: Timer?
    private var channel: Chrome?
    private weak var selecting: Chrome?
    private var recoveredSelection = false
    private weak var releasingNative: Chrome?
    private var releaseRetry: Task<Void, Never>?
    private var deadline = Date.distantFuture
    private var items = [Item]()
    private var mirrors = [Mirror]()
    private var lastPoll = Date.distantPast
    private var lastConfirmation = Date.distantPast
    private var directConfirmation: ContinuousClock.Instant?
    private var menuAction = Date.distantPast
    private var refreshRequested = false
    private var pendingNotice: String?
    private var adjusting = false
    private var switching = false
    private var focusID: String?
    private var resizing: String?
    private var dropping: String?
    private var offeredInput = false
    private var offeredNativeInput = false
    private(set) var directInput = false
    private(set) var nativeInput = false
    private var hoverEnabled = false
    private var scrollDue = ContinuousClock.now
    private weak var inputTarget: Board?
    private var inputGeneration = 0
    private struct PendingInput {
        let box: CGRect
        let enqueued = ContinuousClock.now
        var action: MirrorInput
    }
    private var inputs = [PendingInput]()
    private final class Hover {
        let board: Board
        let input: PendingInput
        let completion: (String?) -> Void

        init(_ board: Board, _ input: PendingInput, _ completion: @escaping (String?) -> Void) {
            self.board = board
            self.input = input
            self.completion = completion
        }
    }
    private var latestHover: Hover?
    private var hoverDue = ContinuousClock.now

    func connect(_ destination: Endpoint, password: String, desktop: Bool = false, onFirstFrame: (() -> Void)? = nil) {
        disconnect()
        guard destination.valid, !password.isEmpty else {
            onError?("请输入主机、用户名和密码。")
            return
        }
        startedAt = ProcessInfo.processInfo.systemUptime
        firstFrame = onFirstFrame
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
            } catch VNCError.authenticationFailed {
                guard self?.engine === session else { return }
                self?.disconnect()
                self?.onAuthenticationFailure?()
            } catch VNCError.unsupportedFeature {
                if self?.engine === session { self?.end("对方不支持请求的共享功能。请检查高性能屏幕共享是否可用。") }
            } catch {
                if self?.engine === session { self?.end("连接失败，请检查网络和对方的屏幕共享设置。") }
            }
        }
        onStatus?("正在连接屏幕共享…")
    }

    func disconnect() {
        timer?.invalidate()
        timer = nil
        connectionTask?.cancel()
        connectionTask = nil
        recoveredSelection = false
        releasingNative = nil
        releaseRetry?.cancel()
        releaseRetry = nil
        desktopView?.stop()
        desktopView = nil
        output = .windows
        receivedFrame = false
        firstFrame = nil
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
        selecting = nil
        cancelInput()
        cancelHover()
        directConfirmation = nil
        directInput = false
        nativeInput = false
        hoverEnabled = false
        offeredInput = false
        offeredNativeInput = false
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
        menuAction = .distantPast
        if !old.isEmpty { onMirrors?([]) }
    }

    func showDesktop() {
        guard receivedFrame, output == .windows, engine != nil else { return }
        output = .desktop
        releasingNative = nil
        releaseRetry?.cancel()
        releaseRetry = nil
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
        releaseRetry?.cancel()
        releaseRetry = nil
        if output == .windows, endpoint?.peerID != nil, !nativeInput,
           mirrors.contains(where: { !$0.item.isChrome && !$0.board.viewOnly }) {
            // If a poll is in flight, the timer will call refresh again once
            // it completes. Retain this marker only until the next list.
            releasingNative = ch
        }
        refreshRequested = true
        resetMirrors()
        items.removeAll()
        guard !ch.busy else { return }
        refreshRequested = false
        let afterRelease = releasingNative === ch
        releasingNative = nil
        onStatus?("正在获取应用窗口…")
        ch.send(["op": "list"]) { [weak self, weak ch] reply in
            guard let self, let ch, self.channel === ch, self.output != .desktop, !self.refreshRequested else { return }
            guard let items = reply.items, reply.error == nil else {
                self.windowChannelFailed("无法读取窗口，请确认共享端已允许录屏后重试。")
                return
            }
            if afterRelease, items.isEmpty, let target = self.endpoint, let current = self.engine {
                // AX may briefly lack matching CG frames as layout is restored.
                // Re-list once, without carrying a selection or input grants.
                self.releaseRetry = Task { [weak self, weak ch, weak current] in
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    guard !Task.isCancelled, let self, let ch, let current,
                          self.channel === ch, self.engine === current, self.endpoint == target,
                          self.output == .windows, self.mirrors.isEmpty, !self.refreshRequested,
                          current.connectionState.isConnected, current.isHighPerformanceMode else { return }
                    self.releaseRetry = nil
                    self.refresh()
                }
                return
            }
            self.output = .windows
            self.offeredInput = self.endpoint?.peerID != nil && reply.directInput == true
            self.offeredNativeInput = self.endpoint?.peerID != nil && reply.nativeInput == true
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
        guard selected.count == ids.count, items.filter({ ids.contains($0.id) }).count == ids.count,
              selected.allSatisfy({ $0.viewOnly != true || (endpoint?.peerID != nil && !$0.isChrome) }) else {
            mappingFailed("窗口已变化，请重新选择。")
            return
        }
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main, screen.backingScaleFactor == 2 else {
            onNotice?("请将窗口移到 Retina 显示器后重试。")
            return
        }
        let useNative = offeredNativeInput && selected.contains { !$0.isChrome && $0.viewOnly != true }
        guard !offeredNativeInput || !selected.contains(where: { !$0.isChrome }) ||
                !selected.contains(where: { $0.isChrome }) else {
            onNotice?("后台操作时，请将 Chrome 和其他应用分开打开。")
            return
        }
        guard !useNative || selected.allSatisfy({ item in
            item.instance?.isEmpty == false && item.pid != nil && item.number != nil
        }) else {
            mappingFailed("无法核对后台窗口，请刷新后重试。")
            return
        }
        let area = screen.visibleFrame
        onStatus?("正在打开所选窗口…")
        var select: [String: Any] = ["op": "select", "ids": ids, "width": Int(area.width), "height": Int(area.height)]
        let useDirect = offeredInput && selected.allSatisfy { $0.isChrome && $0.viewOnly != true }
        if useDirect { select["directInput"] = true }
        if useNative { select["nativeInput"] = true }
        selecting = ch
        ch.send(select) {
            [weak self, weak ch] reply in
            let received = ContinuousClock.now
            guard let self, let ch, self.channel === ch, self.selecting === ch,
                  self.output == .windows, !self.refreshRequested, let session = self.engine, let endpoint = self.endpoint else { return }
            self.selecting = nil
            guard reply.error == nil, let states = reply.states, states.map({ $0.id }) == ids,
                  Set(states.map({ $0.number })).count == ids.count,
                  zip(selected, states).allSatisfy({ item, state in
                      self.matches(state, item: item, native: useNative)
                  }) else {
                switch reply.error {
                case "unavailable": self.mappingFailed("共享端的输入设置已变化，请重新选择窗口。")
                case "focus": self.mappingFailed("远端窗口未能获得焦点。请在内嵌桌面检查是否有系统提示，再重新选择。")
                case "changed": self.mappingFailed("窗口位置或大小已变化，请重新选择。")
                default: self.mappingFailed("无法定位所选窗口，请确认窗口仍可见后重试。")
                }
                return
            }
            guard useDirect == (reply.directInput == true), useNative == (reply.nativeInput == true) else {
                self.mappingFailed("无法确认共享端的输入模式，请重新选择窗口。")
                return
            }
            self.nativeInput = useNative
            self.directInput = useDirect || useNative
            self.hoverEnabled = self.directInput && reply.hover == true
            self.adjusting = true
            for (item, state) in zip(selected, states) {
                guard let board = Board(state: state, owner: self, session: session, endpoint: endpoint) else {
                    self.mappingFailed("无法启动 Metal 显示，请重新打开应用。")
                    return
                }
                let localFrame = board.viewOnly || useNative
                let style: NSWindow.StyleMask = localFrame
                    ? [.titled, .closable, .miniaturizable] : [.borderless, .miniaturizable]
                var size = state.box.rect.size
                if localFrame {
                    // Fit locally without changing the dimensions requested from the feed.
                    let frame = MirrorWindow.frameRect(forContentRect: NSRect(origin: .zero, size: size), styleMask: style)
                    let scale = min(1, area.width / size.width, (area.height - (frame.height - size.height)) / size.height)
                    size = NSSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
                }
                let window = MirrorWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style,
                                          backing: .buffered, defer: false, screen: screen)
                var frame = window.frame
                let x = states.count == 1 ? area.midX - frame.width/2 :
                    (self.mirrors.isEmpty ? area.minX : area.maxX - frame.width)
                frame.origin = NSPoint(x: round(x), y: round(area.midY-frame.height/2))
                window.setFrame(frame, display: false)
                let title = item.title.isEmpty ? item.applicationName : item.title
                window.title = board.viewOnly ? "只读 · " + title : title
                window.contentView = board
                window.isOpaque = false
                window.backgroundColor = .clear
                window.hasShadow = true
                window.isReleasedWhenClosed = false
                window.acceptsMouseMovedEvents = !board.viewOnly
                if !localFrame {
                    window.minSize = NSSize(width: 540, height: 340)
                    window.maxSize = NSSize(width: 2048, height: states.count == 2 ? 956 : 960)
                }
                window.delegate = self
                window.makeFirstResponder(board)
                self.mirrors.append(Mirror(item: item, window: window, board: board))
            }
            for mirror in self.mirrors.reversed() { mirror.window.orderFront(nil) }
            self.mirrors.first?.window.makeKeyAndOrderFront(nil)
            self.adjusting = false
            if self.apply(reply, received: received) { self.onMirrors?(selected) }
        }
    }

    private func matches(_ state: RemoteWindow, item: Item, native: Bool) -> Bool {
        state.matches(item) && (state.nativeInput == true) == (native && item.viewOnly != true)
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
        guard !directInput else { return }
        guard let target = mirrors.first(where: { !$0.board.viewOnly && $0.board.canSend }) else {
            onNotice?("请先点选可操作的窗口。")
            return
        }
        target.board.switchRemoteInputSource(nil)
    }

    func mappingFailed(_ message: String) {
        guard output == .windows else { return }
        pendingNotice = message
        refresh()
    }

    // A menu may close on mouse-up. Don't deliver a second click using
    // coordinates from the previous menu, even if a poll was already in flight.
    func recheckAfterMenu() {
        menuAction = Date()
        lastPoll = .distantPast
    }

    func allowsInput(_ board: Board) -> Bool {
        guard !board.viewOnly, lastConfirmation >= menuAction, !switching, dropping == nil, resizing == nil, !refreshRequested,
              engine?.connectionState.isConnected == true, engine?.isHighPerformanceMode == true,
              mirrors.contains(where: { $0.board === board }) else { return false }
        if directInput {
            guard let directConfirmation else { return false }
            return ContinuousClock.now - directConfirmation < .milliseconds(600)
        }
        return Date().timeIntervalSince(lastConfirmation) < 0.6
    }

    func requestFocus(_ board: Board) {
        guard !directInput, !adjusting, dropping == nil,
              mirrors.contains(where: { $0.board === board }) else { return }
        guard !board.viewOnly else {
            // The user may have switched away before the next timer tick.
            if focusID != nil { focusID = nil; switching = false }
            return
        }
        if switching || !board.remoteFocus || Date().timeIntervalSince(lastConfirmation) >= 0.6 {
            focusID = board.remoteID
            switching = true
        }
    }

    // The channel is shared with polls and layout commands. Invalidate callbacks
    // as well as unsent events when the local target changes, even A → B → A.
    func cancelInput(_ board: Board? = nil) {
        guard board == nil || board === inputTarget else { return }
        inputGeneration &+= 1
        inputTarget = nil
        inputs.removeAll()
    }

    func enqueue(_ action: MirrorInput, for board: Board) {
        if case .hover = action { return }
        guard directInput, board.canSend, allowsInput(board) else {
            cancelInput(board)
            board.inputFailed("画面已变化，请确认后重试。")
            return
        }
        if inputTarget !== board {
            cancelInput()
            inputTarget = board
        }
        // Coalesce only adjacent samples for the same point, without renewing
        // their original deadline or crossing a key, click or target change.
        if case let .scroll(x, y, dx, dy) = action {
            guard nativeInput, dx != 0 || dy != 0,
                  (-2048...2048).contains(dx), (-2048...2048).contains(dy) else { return }
            if let last = inputs.last, last.box == board.box,
               case let .scroll(px, py, sx, sy) = last.action, x == px, y == py {
                let horizontal = max(-2048, min(2048, sx + dx))
                let vertical = max(-2048, min(2048, sy + dy))
                if horizontal == 0 && vertical == 0 { inputs.removeLast() }
                else {
                    inputs[inputs.count - 1].action = .scroll(x:x, y:y, dx:horizontal, dy:vertical)
                }
                return
            }
        }
        guard inputs.count < 32 else {
            cancelInput()
            board.inputFailed("输入积压，已停止发送。请核对后重试。")
            return
        }
        inputs.append(PendingInput(box: board.box, action: action))
        if channel?.busy == false { tick() }
    }

    private func sendNextInput(_ ch: Chrome) {
        guard directInput, let board = inputTarget, let next = inputs.first else { return }
        if case .scroll = next.action, ContinuousClock.now < scrollDue { return }
        guard board.canSend, allowsInput(board), board.box == next.box,
              ContinuousClock.now - next.enqueued < .milliseconds(500),
              board.permits(next.action),
              let command = next.action.command(id: board.remoteID, number: board.number, box: next.box,
                                                nativeInput: nativeInput) else {
            cancelInput()
            board.inputFailed("输入已暂停，请确认窗口后重试。")
            return
        }
        inputs.removeFirst()
        if case .scroll = next.action { scrollDue = .now + .milliseconds(16) }
        let generation = inputGeneration
        ch.send(command) { [weak self, weak board] reply in
            guard let self, let board, self.inputGeneration == generation, self.inputTarget === board else { return }
            guard reply.done == true, reply.error == nil else {
                self.cancelInput()
                let message: String
                switch reply.error {
                case "focus":
                    if case .click = next.action { message = "共享端正在使用其他窗口，请稍后重试。" }
                    else { message = "请核对已输入的内容，再点击输入框继续。" }
                case "stale": message = "窗口已变化，请核对后重试。"
                case "blocked": message = "请在内嵌桌面处理弹窗后重试。"
                case "unsupported": message = "此操作请切换到内嵌桌面。"
                case "unavailable": message = "请检查共享端的后台操作开关和辅助功能权限。"
                default: message = "无法确认输入结果，请核对窗口后重试。"
                }
                board.inputFailed(message)
                self.lastPoll = .distantPast
                return
            }
            board.inputAccepted()
            if !self.inputs.isEmpty { self.tick() }
        }
    }

    // Only the most recent point can update a cursor, even if an earlier request
    // is still in flight. Motion never takes ownership of the keyboard queue.
    func hover(x: Int, y: Int, for board: Board, completion: @escaping (String?) -> Void) {
        let input = PendingInput(box: board.box, action: .hover(x: x, y: y))
        let hover = Hover(board, input, completion)
        guard validHover(hover) else {
            cancelHover(board)
            return
        }
        latestHover = hover
        if channel?.busy == false, ContinuousClock.now >= hoverDue { tick() }
    }

    func cancelHover(_ board: Board? = nil) {
        if board == nil || board === latestHover?.board { latestHover = nil }
    }

    private func validHover(_ hover: Hover) -> Bool {
        let board = hover.board, input = hover.input
        return hoverEnabled && allowsInput(board) && board.canHover && board.box == input.box &&
            ContinuousClock.now - input.enqueued < .milliseconds(500) && board.permits(input.action)
    }

    private func sendHover(_ ch: Chrome) {
        guard let hover = latestHover, ContinuousClock.now >= hoverDue else { return }
        guard validHover(hover),
              let command = hover.input.action.command(id: hover.board.remoteID, number: hover.board.number,
                                                       box: hover.input.box) else {
            latestHover = nil
            return
        }
        hoverDue = .now + .milliseconds(33)
        ch.send(command) { [weak self, weak ch, weak hover] reply in
            guard let self, let ch, self.channel === ch else { return }
            defer { if !self.inputs.isEmpty { self.tick() } }
            guard let hover, self.latestHover === hover else { return }
            self.latestHover = nil
            guard self.validHover(hover) else { return }
            hover.completion(reply.done == true && reply.error == nil ? reply.cursor : nil)
        }
    }

    private func tick() {
        guard let session = engine, let endpoint else { return }
        if session.highPerformanceFallbackReason != nil {
            end("远端已回退到标准共享，当前会话无法按 2× 透传。可在窗口列表查看原图。")
            return
        }
        if Date() > deadline {
            if !session.connectionState.isConnected {
                end("屏幕共享连接超时，请检查远端的共享设置和网络。")
            } else if !session.isHighPerformanceMode {
                end("已连接，但未协商高性能模式。请检查远端支持情况和已有会话。")
            } else if let frame = session.videoBandRenderer.latestComposedFrame {
                end("高性能首帧为 \(CVPixelBufferGetWidth(frame)) × \(CVPixelBufferGetHeight(frame))，需要 3840 × 2160。")
            } else {
                end("已协商高性能模式，但未收到首帧。")
            }
            return
        }
        guard session.connectionState.isConnected, session.isHighPerformanceMode,
              let frame = session.videoBandRenderer.latestComposedFrame,
              CVPixelBufferGetWidth(frame) == 3840, CVPixelBufferGetHeight(frame) == 2160 else {
            if receivedFrame { end("高性能连接中断或显示尺寸改变，请重新连接。") }
            return
        }
        if !receivedFrame {
            onFirstVideo?(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        }
        receivedFrame = true
        if let ready = firstFrame {
            firstFrame = nil
            ready()
        }
        deadline = .distantFuture
        for mirror in mirrors { mirror.board.expirePopups() }
        if let ch = channel, ch.busy {
            if Date().timeIntervalSince(ch.sent) > 8 {
                windowChannelFailed("窗口操作超时，请检查共享端权限及网络连接。")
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
                // EOF during select leaves the remote outcome unknown. Reuse
                // only the verified display session, never the selection,
                // channel grants or input. tick revalidates the HP frame.
                if self.output == .windows, self.receivedFrame, self.endpoint?.peerID != nil,
                   self.selecting === ch, self.mirrors.isEmpty, !self.refreshRequested,
                   !self.recoveredSelection {
                    self.recoveredSelection = true
                    self.channel = nil
                    ch.stop()
                    self.resetMirrors()
                    self.items.removeAll()
                    self.pendingNotice = "选窗时控制连接中断，已重新获取列表，请重新选择窗口。"
                    self.tick()
                } else {
                    self.windowChannelFailed("窗口连接已中断，请确认对方仍在共享后重试。")
                }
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
                if !self.nativeInput && !first.board.viewOnly { first.window.maxSize = NSSize(width: 2048, height: 960) }
                if !first.window.isMiniaturized { first.window.makeKeyAndOrderFront(nil) }
            }
        } else if !directInput, let id = focusID {
            focusID = nil
            switching = true
            ch.send(["op": "focus", "id": id]) { [weak self] reply in
                guard let self else { return }
                self.switching = self.focusID != nil
                self.apply(reply)
            }
        } else if !nativeInput, let board = mirrors.first(where: { !$0.board.viewOnly && $0.board.desired != nil })?.board,
                  let size = board.desired {
            board.desired = nil
            resizing = board.remoteID
            ch.send(["op": "size", "id": board.remoteID, "width": Int(size.width), "height": Int(size.height)]) {
                [weak self] reply in
                self?.resizing = nil
                self?.apply(reply)
            }
        } else if !nativeInput, let board = mirrors.first(where: { !$0.board.viewOnly && $0.board.offset != nil })?.board,
                  let x = board.offset {
            board.offset = nil
            resizing = board.remoteID
            ch.send(["op": "pan", "id": board.remoteID, "x": x]) { [weak self] reply in
                self?.resizing = nil
                self?.apply(reply)
            }
        } else if Date().timeIntervalSince(lastPoll) > (mirrors.contains { $0.board.hasPopups } ? 0.07 : 0.14) {
            lastPoll = Date()
            ch.send(["op": "poll"]) { [weak self] reply in
                guard let self, self.apply(reply), self.directInput else { return }
                self.lastPoll = Date()
                if !self.inputs.isEmpty { self.tick() }
            }
        } else if !inputs.isEmpty {
            sendNextInput(ch)
        } else {
            sendHover(ch)
        }
    }

    @discardableResult private func apply(_ reply: ChromeReply, received: ContinuousClock.Instant = .now) -> Bool {
        guard !mirrors.isEmpty, dropping == nil, !refreshRequested else { return false }
        guard !directInput || reply.error == nil, let states = reply.states, states.count == mirrors.count else {
            mappingFailed("窗口已不可用，请重新选择。")
            return false
        }
        for (mirror, state) in zip(mirrors, states) {
            let board = mirror.board, window = mirror.window
            guard matches(state, item: mirror.item, native: nativeInput),
                  state.number == board.number, state.pid == board.pid else {
                mappingFailed("窗口或操作权限已变化，请重新选择。")
                return false
            }
            guard window.backingScaleFactor == 2 else {
                mappingFailed("请在 Retina 显示器上打开窗口。")
                return false
            }
            board.configure(state)
            if !nativeInput, !board.viewOnly, board.desired == nil, board.localAction == 0, board.bounds.size != board.box.size {
                adjusting = true
                let frame = NSRect(x: window.frame.minX, y: window.frame.maxY-board.box.height,
                                   width: board.box.width, height: board.box.height)
                window.setFrame(frame, display: true)
                adjusting = false
            }
            board.drawableSize = CGSize(width: board.bounds.width*2, height: board.bounds.height*2)
        }
        lastConfirmation = channel?.sent ?? .distantPast
        // Keep the command timestamp for the menu fence. Direct input follows
        // the host's lease, renewed when the controller reply is validated.
        if directInput {
            directConfirmation = received
            for mirror in mirrors { mirror.board.confirmedInputState() }
        }
        return true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let window = notification.object as? MirrorWindow, let board = window.contentView as? Board {
            requestFocus(board)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? MirrorWindow, let board = window.contentView as? Board else { return }
        cancelInput(board)
        board.resignInput()
    }

    func windowDidMove(_ notification: Notification) {
        guard !adjusting, let window = notification.object as? MirrorWindow,
              let board = window.contentView as? Board else { return }
        cancelHover(board)
        guard !nativeInput, !board.viewOnly, let screen = window.screen, window.frame.width > 1920 else { return }
        let x = Int(max(1920-window.frame.width, min(0,window.frame.minX-screen.frame.minX)).rounded())
        if x != Int(board.box.minX) || resizing == board.remoteID {
            cancelInput(board)
            board.offset = x
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? MirrorWindow, let board = window.contentView as? Board else { return }
        board.drawableSize = CGSize(width: board.bounds.width*2, height: board.bounds.height*2)
        if !nativeInput, !board.viewOnly, !adjusting {
            cancelInput(board)
            cancelHover(board)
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
        cancelInput()
        cancelHover()
        let removed = mirrors.remove(at: index)
        removed.board.stop()
        removed.window.delegate = nil
        dropping = removed.item.id
        switching = true
        focusID = nil
        onMirrors?(mirrors.map { $0.item })
    }
}
