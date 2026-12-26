import AppKit
import SwiftUI
import Network

@MainActor final class Workspace: ObservableObject {
    enum Stage { case setup, browsing, picker, authenticating, connecting, streaming, desktop }
    enum ScreenClient: String { case embedded, apple }
    @Published var screenClient = ScreenClient(rawValue: UserDefaults.standard.string(forKey: "screenClient") ?? "") ?? .embedded {
        didSet { UserDefaults.standard.set(screenClient.rawValue, forKey: "screenClient") }
    }
    @Published private(set) var desktop: DesktopView?
    @Published private(set) var desktopLogin = false
    // A typed screen address is not an SSH profile and must never trigger SSH.
    private var screenOnly = false
    private var loginOrigin: Stage = .setup
    var canSwitchToWindows: Bool { !screenOnly && stage == .desktop && connected }

    @Published var stage: Stage = .setup
    @Published var devices: [Endpoint] = []
    @Published var device: Endpoint?
    @Published var mode: PickMode = .windows
    @Published var items: [Item] = []
    @Published var active: [Item] = []
    @Published var selection = Selection()
    @Published var previews: [String: CGImage] = [:]
    @Published var waiting: Set<String> = []
    @Published var notice = ""
    @Published var status = ""
    @Published var editing = false
    @Published var settings = false
    @Published var connected = false
    var showPanel: () -> Void = {}
    var hidePanel: () -> Void = {}
    var changed: () -> Void = {}
    private let session = Session()
    private var lookup: Task<Void, Never>?
    private var browser: Chrome?
    private var access: NWConnection?
    private var epoch = 0
    private var wantsOpen = false
    private var pendingApplication: Set<String>?
    private let profilesKey = "savedDestinations"
    let chromeIcon: NSImage? = {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }()

    init() {
        if let data = UserDefaults.standard.data(forKey:profilesKey),
           let profiles = try? JSONDecoder().decode([Endpoint].self, from:data) {
            devices = profiles.filter { $0.valid && $0.peerID == nil }
            device = devices.first
        }
        session.onStatus = { [weak self] text in self?.status = text }
        session.onNotice = { [weak self] text in
            guard let self else { return }
            self.wantsOpen = false
            self.notice = text
            if self.stage == .connecting { self.stage = .picker; self.showPanel() }
        }
        session.onDesktop = { [weak self] view in
            guard let self else { return }
            self.connected = true
            self.desktop = view
            self.desktopLogin = false
            self.active = []
            self.items = []
            self.stage = .desktop
            self.status = ""
            self.changed()
            self.showPanel()
        }
        session.onList = { [weak self] catalog in self?.receivedList(catalog) }
        session.onMirrors = { [weak self] visible in
            guard let self else { return }
            self.active = visible
            self.changed()
            if !visible.isEmpty {
                self.stage = .streaming
                self.clearPreviews()
                self.hidePanel()
            }
        }
        session.onError = { [weak self] message in
            guard let self else { return }
            self.lookup?.cancel()
            self.lookup = nil
            self.connected = false
            if self.desktop != nil { self.settings = false }
            self.desktop = nil
            self.desktopLogin = false
            self.active = []
            self.wantsOpen = false
            self.pendingApplication = nil
            self.stage = self.items.isEmpty ? .setup : .picker
            self.notice = message
            self.changed()
            self.showPanel()
        }
    }

    var chosen: [String] { selection.ids }
    var canOpen: Bool { stage == .picker && selection.fits(items.map(\.id)) }
    var canSelectAll: Bool { !items.isEmpty && items.count <= Selection.limit }
    var allSelected: Bool { canSelectAll && chosen.count == items.count }

    func pickMode(_ value: PickMode) {
        if mode != value { mode = value; selection.clear() }
    }

    func toggle(_ item: Item) {
        guard stage == .picker, items.contains(item) else { return }
        _ = selection.toggle(item.id)
    }

    func toggleAll() {
        guard stage == .picker else { return }
        if !canSelectAll { pickMode(.windows); return }
        if allSelected { selection.clear() }
        else { selection.selectAll(items.map(\.id)) }
    }

    private func remember(_ destination: Endpoint) {
        devices.removeAll { $0.id == destination.id }
        devices.insert(destination, at:0)
        storeDevices()
    }

    private func storeDevices() {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey:profilesKey)
        }
    }

    func forget(_ endpoint: Endpoint) {
        devices.removeAll { $0.id == endpoint.id }
        storeDevices()
        if device == endpoint {
            disconnect()
            device = devices.first
        }
    }

    private func clearPreviews() {
        epoch &+= 1
        previews.removeAll()
        waiting.removeAll()
    }

    func disconnect() {
        lookup?.cancel()
        lookup=nil
        access?.cancel()
        access = nil
        browser?.stop()
        browser = nil
        session.disconnect()
        if desktop != nil { settings = false }
        desktop = nil
        screenOnly = false
        desktopLogin = false
        clearPreviews()
        items = []
        active = []
        connected = false
        selection.clear()
        pendingApplication = nil
        wantsOpen = false
        stage = .setup
        notice = ""
        status = ""
        changed()
    }

    enum ScreenTarget {
        case paired(KnownMac)
        case address(String, user: String)
    }

    func shareScreen(_ target: ScreenTarget) {
        guard stage == .setup, !connected, active.isEmpty, !DeviceCenter.shared.busy,
              DeviceCenter.shared.pairing == nil else { return }
        disconnect()
        DeviceCenter.shared.message = ""
        device = nil
        let client = screenClient
        stage = .browsing
        status = "正在准备屏幕共享…"
        lookup = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let host: String
                switch target {
                case .address(let address, let user):
                    if client == .embedded {
                        let target = Endpoint(host: address, user: user)
                        guard ScreenSharing.destination(address) != nil, target.valid else {
                            throw PeerFailure.malformed
                        }
                        self?.screenOnly = true
                        self?.beginDesktopLogin(target)
                        return
                    }
                    host = address
                case .paired(let mac):
                    self?.status = "正在验证设备身份…"
                    if client == .embedded {
                        let endpoint = try await DeviceCenter.shared.screenEndpoint(mac)
                        guard !Task.isCancelled else { return }
                        self?.beginDesktopLogin(endpoint)
                        return
                    }
                    host = try await DeviceCenter.shared.screenAddress(mac)
                }
                guard !Task.isCancelled else { return }
                self?.status = "正在打开苹果屏幕共享…"
                try await ScreenSharing.open(host)
                guard !Task.isCancelled else { return }
                self?.lookup = nil
                self?.stage = .setup
                self?.status = ""
            } catch {
                guard !Task.isCancelled else { return }
                self?.lookup = nil
                self?.browseFailed((error as? PeerFailure)?.localizedDescription ??
                    "无法打开苹果“屏幕共享”。请检查地址或切换到内嵌桌面。")
            }
        }
    }

    private func beginDesktopLogin(_ target: Endpoint) {
        lookup = nil
        device = target
        status = ""
        desktopLogin = true
        loginOrigin = stage == .picker ? .picker : .setup
        stage = .authenticating
    }

    func cancelLogin() {
        guard stage == .authenticating else { return }
        desktopLogin = false
        if loginOrigin == .picker { stage = .picker }
        else { disconnect() }
    }

    // This in-session action always reuses the current engine. The saved
    // client preference only applies to a new desktop connection.
    func showDesktop() {
        guard let device, stage == .picker || stage == .streaming else { return }
        notice = ""
        if !connected { beginDesktopLogin(device); return }
        clearPreviews()
        selection.clear()
        wantsOpen = false
        pendingApplication = nil
        items = []
        stage = .connecting
        status = "正在切换到桌面…"
        showPanel()
        session.showDesktop()
    }

    func showWindows() {
        guard canSwitchToWindows, let device else { return }
        desktop?.releaseInput()
        notice = ""
        stage = .browsing
        status = "正在获取窗口…"
        lookup = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if let id = device.peerID {
                do {
                    guard let mac = DeviceCenter.shared.devices.first(where: { $0.id == id }),
                          try await DeviceCenter.shared.resolve(mac) == device else { throw PeerFailure.trust }
                } catch {
                    guard let self, !Task.isCancelled, self.desktop != nil else { return }
                    self.lookup = nil
                    self.notice = (error as? PeerFailure ?? .transport).localizedDescription
                    self.stage = .desktop
                    self.changed()
                    return
                }
            }
            guard let self, !Task.isCancelled, self.connected, self.desktop != nil else { return }
            self.lookup = nil
            self.desktop = nil
            self.session.showWindows()
        }
    }

    func browsePaired(_ mac:KnownMac) {
        disconnect()
        device=nil
        status="正在验证设备身份…"
        stage = .browsing
        lookup=Task { [weak self] in
            do {
                let target=try await DeviceCenter.shared.resolve(mac)
                guard let self,!Task.isCancelled else { return }
                self.lookup=nil
                self.browse(target)
            } catch {
                guard let self,!Task.isCancelled else { return }
                self.lookup=nil
                self.browseFailed((error as? PeerFailure ?? .transport).localizedDescription)
            }
        }
    }

    func browse(_ destination: Endpoint) {
        guard destination.valid else { notice = "请检查主机名和账户名称。"; return }
        disconnect()
        device = destination
        stage = .browsing
        status = "正在获取窗口…"
        fetchWindows(destination, allowNetworkCheck:true)
    }

    private func fetchWindows(_ destination: Endpoint, allowNetworkCheck: Bool) {
        let ch = Chrome(endpoint:destination)
        browser = ch
        ch.onEnd = { [weak self, weak ch] in
            guard let self, let ch, self.browser === ch else { return }
            if allowNetworkCheck && ch.networkFailure {
                self.browser = nil
                self.checkAccess(destination)
            } else {
                self.browseFailed(ch.hint ?? "无法通过 SSH 连接。请检查远程登录、主机指纹和密钥。")
            }
        }
        do {
            try ch.start()
            ch.send(["op":"list"]) { [weak self, weak ch] reply in
                guard let self, let ch, self.browser === ch else { return }
                guard reply.error == nil, let list = reply.items else {
                    self.browseFailed("无法获取窗口。请检查远端 Chrome 的自动化权限。")
                    return
                }
                ch.stop()
                self.browser = nil
                if destination.peerID == nil { self.remember(destination) }
                self.items = list
                self.stage = .picker
                self.startPreviews()
                self.changed()
            }
        } catch {
            browseFailed((error as? PeerFailure)?.localizedDescription ?? "无法启动窗口浏览，请检查本机 SSH。")
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+16) { [weak self, weak ch] in
            guard let self, let ch, self.browser === ch else { return }
            self.browseFailed("获取窗口超时，请检查远端连接与权限。")
        }
    }

    // Give macOS a foreground request to authorize after a helper was denied.
    // Retry the original operation only once and only for the selected host.
    private func checkAccess(_ destination: Endpoint) {
        let connection = NWConnection(host:NWEndpoint.Host(destination.host), port:22, using:.tcp)
        access = connection
        status = "正在检查本地网络访问权限…"
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            DispatchQueue.main.async {
                guard let self, let connection, self.access === connection else { return }
                switch state {
                case .ready:
                    connection.cancel()
                    self.access = nil
                    self.status = "正在获取窗口…"
                    self.fetchWindows(destination, allowNetworkCheck:false)
                case .waiting:
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                        self.status = "请在系统设置的“隐私与安全性 → 本地网络”中允许 Paneport。"
                    }
                case .failed:
                    self.browseFailed("请检查 Mac 地址、远程登录和 Paneport 的本地网络权限。")
                default:break
                }
            }
        }
        connection.start(queue:.main)
        DispatchQueue.main.asyncAfter(deadline:.now()+25) { [weak self, weak connection] in
            guard let self, let connection, self.access === connection else { return }
            self.browseFailed("请核对地址，并在“隐私与安全性 → 本地网络”中允许 Paneport 后重试。")
        }
    }

    private func browseFailed(_ message: String) {
        access?.cancel()
        access = nil
        browser?.stop()
        browser = nil
        notice = message
        stage = .setup
        changed()
    }

    func refresh() {
        guard let device else { return }
        if !connected { browse(device); return }
        notice = ""
        wantsOpen = false
        active = []
        clearPreviews()
        selection.clear()
        stage = .browsing
        status = "正在刷新窗口…"
        session.refresh()
        showPanel()
        changed()
    }

    private func startPreviews() {
        clearPreviews()
        guard let device else { return }
        let current = epoch
        let pending = items.filter { $0.number != nil && $0.pid != nil }
        waiting = Set(pending.map(\.id))
        Task { [weak self] in
            for item in pending {
                guard self?.epoch == current, let number = item.number, let pid = item.pid else { return }
                let pipe:LocalChannel?
                if device.peerID != nil {
                    pipe=try? DeviceCenter.shared.open(device,kind:"frame",number:number,pid:pid)
                } else { pipe=nil }
                let picture = await Task.detached(priority:.userInitiated) {
                    Thumbnails.read(device, number:number, pid:pid, direct:pipe)
                }.value
                guard let self, self.epoch == current else { return }
                self.previews[item.id] = picture
                self.waiting.remove(item.id)
            }
        }
    }

    func requestOpen() {
        guard canOpen else { return }
        notice = ""
        if connected {
            stage = .connecting
            status = "正在打开窗口…"
            session.open(ids:chosen)
        } else {
            desktopLogin = false
            loginOrigin = .picker
            stage = .authenticating
        }
    }

    func signIn(_ secret: String) {
        guard let device, !secret.isEmpty, stage == .authenticating else { return }
        stage = .connecting
        status = "正在建立高性能连接…"
        let isDesktop = desktopLogin
        wantsOpen = !isDesktop
        pendingApplication = !isDesktop && mode == .application ? Set(chosen) : nil
        clearPreviews()
        if let id=device.peerID {
            guard let mac=DeviceCenter.shared.devices.first(where: { $0.id == id }) else {
                browseFailed(PeerFailure.trust.localizedDescription); return
            }
            status="正在确认远端地址…"
            lookup=Task { [weak self] in
                do {
                    let target = isDesktop ? try await DeviceCenter.shared.screenEndpoint(mac) : try await DeviceCenter.shared.resolve(mac)
                    guard let self,!Task.isCancelled else { return }
                    self.lookup=nil
                    guard target==device else {
                        self.browseFailed("对方的地址或账户已更改，请重新选择设备。")
                        return
                    }
                    self.session.connect(target,password:secret, desktop:isDesktop)
                } catch {
                    guard let self,!Task.isCancelled else { return }
                    self.lookup=nil
                    self.browseFailed((error as? PeerFailure ?? .transport).localizedDescription)
                }
            }
        } else {
            session.connect(device,password:secret, desktop:isDesktop)
        }
    }

    private func receivedList(_ catalog: [Item]) {
        connected = true
        desktopLogin = false
        active = []
        items = catalog
        changed()
        let ids = catalog.map(\.id)
        if wantsOpen {
            wantsOpen = false
            let sameApplication = pendingApplication == nil || pendingApplication == Set(ids)
            pendingApplication = nil
            if sameApplication && selection.fits(ids) {
                stage = .connecting
                status = "正在打开窗口…"
                session.open(ids:chosen)
                return
            }
            notice = "远端窗口已变化，请重新选择。"
        }
        selection.clear()
        stage = .picker
        startPreviews()
        showPanel()
    }
    func reveal(_ id: String) { session.reveal(id:id) }
    func close(_ id: String) { session.close(id:id) }
    func switchInput() { session.switchInput() }
}
