import AppKit
import SwiftUI
import Network

/// The high-performance login can temporarily remove windows while the
/// virtual display is attaching. Retry a missing subset, never a changed set.
/// This state belongs only to the login that started with this selection.
@MainActor final class LoginCatalog {
    enum Decision { case open, retry, reselect }

    let device: Endpoint
    let mode: PickMode
    let ids: [String]
    private let expected: [Item]
    private var delays: ArraySlice<Duration> = [.milliseconds(250), .milliseconds(500),
                                               .seconds(1), .milliseconds(1500)]
    private var task: Task<Void, Never>?

    init(device: Endpoint, mode: PickMode, selection: Selection, items: [Item]) {
        self.device = device
        self.mode = mode
        ids = selection.ids
        expected = items.filter { selection.ids.contains($0.id) }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func receive(_ items: [Item], selection: Selection, refresh: @escaping @MainActor () -> Void) -> Decision {
        cancel()
        guard selection.ids == ids, expected.count == ids.count,
              selection.fits(expected.map(\.id)) else { return .reselect }
        if ApplicationGroup.unchanged(expected, in: items, wholeApps: mode == .application),
           selection.fits(items.map(\.id)) { return .open }

        let bundles = Set(expected.map(\.applicationID))
        let relevant = items.filter {
            ids.contains($0.id) || (mode == .application && bundles.contains($0.applicationID))
        }
        let found = Set(relevant.map(\.identity))
        guard device.peerID != nil, relevant.count == found.count,
              found.isStrictSubset(of: Set(expected.map(\.identity))),
              expected.contains(where: { !$0.isChrome && $0.number != nil && $0.pid != nil && !found.contains($0.identity) }),
              let delay = delays.popFirst() else { return .reselect }

        task = Task { @MainActor in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            refresh()
        }
        return .retry
    }
}

@MainActor final class Workspace: ObservableObject {
    enum Stage { case setup, browsing, picker, authenticating, connecting, streaming, desktop }
    enum ScreenClient: String { case embedded, apple }
    @Published var screenClient = ScreenClient(rawValue: UserDefaults.standard.string(forKey: "screenClient") ?? "") ?? .embedded {
        didSet { UserDefaults.standard.set(screenClient.rawValue, forKey: "screenClient") }
    }
    @Published private(set) var desktop: DesktopView?
    @Published private(set) var desktopLogin = false
    @Published private(set) var firstFrameMS: Int?
    // A typed screen address is not an SSH profile and must never trigger SSH.
    private var screenOnly = false
    private var loginOrigin: Stage = .setup
    private let logins = ScreenLogins()
    private var automaticLogin = false
    @Published private(set) var loginHint = ""
    @Published var loginStorageIssue = ""
    var canSwitchToWindows: Bool { !screenOnly && stage == .desktop && connected }

    @Published var stage: Stage = .setup
    @Published var devices: [Endpoint] = []
    @Published var device: Endpoint?
    @Published var mode: PickMode = .windows
    @Published var items: [Item] = []
    @Published var active: [Item] = []
    @Published var selection = Selection()
    @Published var previews: [String: CGImage] = [:]
    @Published var inspecting: Item?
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
    private var pendingSelection: LoginCatalog? {
        didSet { oldValue?.cancel() }
    }
    private var changeLoginFor: String?
    private let profilesKey = "savedDestinations"
    @Published var filteredAppID: String?
    var filteredAppName: String? { applications.first { $0.id == filteredAppID }?.name }
    var visibleItems: [Item] { items.filter { filteredAppID == nil || filteredAppID == $0.applicationID } }
    var applications: [ApplicationGroup] { ApplicationGroup.groups(items) }

    func chooseApplication(_ app: ApplicationGroup) {
        guard stage == .picker, mode == .application else { return }
        if app.ids.count > Selection.limit {
            pickMode(.windows)
            filteredAppID = app.id
            notice = "这个应用有 \(app.ids.count) 个窗口，请从中选择最多 \(Selection.limit) 个。"
        } else if Set(chosen) == Set(app.ids) {
            selection.clear()
        } else {
            selection.selectAll(app.ids)
        }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey:profilesKey),
           let profiles = try? JSONDecoder().decode([Endpoint].self, from:data) {
            devices = profiles.filter { $0.valid && $0.peerID == nil }
            device = devices.first
        }
        session.onFirstVideo = { [weak self] elapsed in self?.firstFrameMS = elapsed }
        session.onStatus = { [weak self] text in self?.status = text }
        session.onNotice = { [weak self] text in
            guard let self else { return }
            self.pendingSelection = nil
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
        session.onAuthenticationFailure = { [weak self] in
            guard let self else { return }
            self.lookup = nil
            self.connected = false
            self.pendingSelection = nil
            self.loginHint = self.automaticLogin ? "自动登录未通过，请核对账户或输入新密码。" : "远端未接受登录，请核对账户和共享权限。"
            self.automaticLogin = false
            self.stage = .authenticating
            self.showPanel()
        }
        session.onError = { [weak self] message in
            guard let self else { return }
            self.lookup?.cancel()
            self.lookup = nil
            self.connected = false
            self.firstFrameMS = nil
            self.automaticLogin = false
            if self.desktop != nil { self.settings = false }
            self.desktop = nil
            self.desktopLogin = false
            self.active = []
            self.pendingSelection = nil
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
        if mode != value { mode = value; selection.clear(); filteredAppID = nil; notice = "" }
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
        inspecting = nil
        epoch &+= 1
        previews.removeAll()
        waiting.removeAll()
    }

    func disconnect() {
        filteredAppID = nil
        lookup?.cancel()
        lookup=nil
        access?.cancel()
        access = nil
        browser?.stop()
        browser = nil
        session.disconnect()
        firstFrameMS = nil
        automaticLogin = false
        loginHint = ""
        if desktop != nil { settings = false }
        desktop = nil
        screenOnly = false
        desktopLogin = false
        clearPreviews()
        items = []
        active = []
        connected = false
        selection.clear()
        pendingSelection = nil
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
        prepareLogin()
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
        pendingSelection = nil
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
                    self.browseFailed("无法获取窗口。请检查共享端的录屏和辅助功能权限。")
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
        pendingSelection = nil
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
        pendingSelection = nil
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

    func originalFrame(_ item: Item) async -> CGImage? {
        guard stage == .picker, let device, device.peerID != nil,
              inspecting == item, items.contains(item),
              let number = item.number, let pid = item.pid,
              let channel = try? DeviceCenter.shared.open(device, kind:"frame", number:number, pid:pid)
        else { return nil }
        let generation = epoch
        let result = await withTaskCancellationHandler {
            await Task.detached(priority:.userInitiated) { Thumbnails.original(channel) }.value
        } onCancel: { channel.close() }
        guard !Task.isCancelled, generation == epoch, inspecting == item else { return nil }
        return result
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
            prepareLogin()
        }
    }

    private var loginID: ScreenLoginID? {
        guard let device, let id = device.peerID,
              let mac = DeviceCenter.shared.devices.first(where: { $0.id == id && $0.canBrowse })
        else { return nil }
        return ScreenLoginID(device, localID: mac.localID)
    }

    var canRememberLogin: Bool { ScreenLogins.canPersist && loginID != nil }
    var rememberByDefault: Bool { canRememberLogin && (loginID.map(logins.matches) ?? false) }

    func hasLogin(_ peer: String) -> Bool { logins.hasRecord(peer) }

    func changeLogin(_ mac: KnownMac) {
        guard !connected, stage == .setup, mac.canBrowse, !DeviceCenter.shared.busy else { return }
        changeLoginFor = mac.id
        notice = "下次连接这台 Mac 时请输入新密码。登录成功后才会更新。"
    }

    func forgetLogin(_ peer: String) {
        if changeLoginFor == peer { changeLoginFor = nil }
        logins.forget(peer) { [weak self] removed in
            self?.objectWillChange.send()
            if !removed {
                self?.loginStorageIssue = "已停用自动登录，但未能移除本机加密记录。请检查文件权限后重试。"
            }
        }
    }

    private func prepareLogin() {
        loginHint = ""
        if let id = loginID, id.peer == changeLoginFor {
            loginHint = "登录成功后更新本机保存的密码。取消勾选会忘记原密码。"
            stage = .authenticating
            return
        }
        guard canRememberLogin, let id = loginID, logins.matches(id) else {
            stage = .authenticating
            return
        }
        stage = .connecting
        status = "正在准备登录…"
        lookup = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let value: String?
            do { value = try await self.logins.read(id) }
            catch { value = nil }
            guard !Task.isCancelled, self.stage == .connecting else { return }
            self.lookup = nil
            guard self.loginID == id else {
                self.browseFailed(PeerFailure.trust.localizedDescription)
                return
            }
            guard let value, !value.isEmpty, self.logins.matches(id) else {
                self.loginHint = "无法读取已存密码，请手动登录。"
                self.stage = .authenticating
                return
            }
            self.connect(value, remember: false, automatic: true)
        }
    }

    func signIn(_ secret: String, remember: Bool) {
        guard stage == .authenticating, !secret.isEmpty else { return }
        connect(secret, remember: remember, automatic: false)
    }

    private func connect(_ secret: String, remember: Bool, automatic: Bool) {
        guard let device else { return }
        stage = .connecting
        status = "正在建立高性能连接…"
        let isDesktop = desktopLogin
        pendingSelection = isDesktop ? nil : LoginCatalog(device: device, mode: mode,
                                                         selection: selection, items: items)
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
                    guard let scope = self.loginID, scope.peer == mac.id,
                          !automatic || self.logins.matches(scope) else {
                        self.browseFailed(PeerFailure.trust.localizedDescription)
                        return
                    }
                    self.automaticLogin = automatic
                    let saveValue = remember && self.canRememberLogin ? secret : nil
                    self.session.connect(target, password: secret, desktop: isDesktop) { [weak self] in
                        guard let self else { return }
                        self.automaticLogin = false
                        guard !automatic, self.loginID == scope else { return }
                        if self.changeLoginFor == scope.peer { self.changeLoginFor = nil }
                        if let saveValue {
                            self.logins.save(saveValue, for: scope) { [weak self] saved in
                                self?.objectWillChange.send()
                                if !saved {
                                    self?.loginStorageIssue = "未能在这台 Mac 上加密保存密码。下次连接时请手动登录。"
                                }
                            }
                        } else if self.logins.matches(scope) {
                            self.forgetLogin(scope.peer)
                        }
                    }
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
        filteredAppID = nil
        if let pending = pendingSelection {
            var decision = LoginCatalog.Decision.reselect
            if stage == .connecting, mode == pending.mode, device == pending.device {
                decision = pending.receive(catalog, selection: selection) { [weak self, weak pending] in
                    guard let self, let pending, self.pendingSelection === pending,
                          self.stage == .connecting, self.connected, self.device == pending.device,
                          self.mode == pending.mode, self.chosen == pending.ids else { return }
                    self.session.refresh()
                }
            }
            if decision == .retry {
                status = "正在等待远端显示器就绪…"
                return
            }
            pendingSelection = nil
            if decision == .open {
                items = catalog
                stage = .connecting
                status = "正在打开窗口…"
                changed()
                session.open(ids: pending.ids)
                return
            }
            notice = "远端窗口或操作权限已变化，请重新选择。"
        }
        items = catalog
        changed()
        selection.clear()
        stage = .picker
        startPreviews()
        showPanel()
    }
    func reveal(_ id: String) { session.reveal(id:id) }
    func close(_ id: String) { session.close(id:id) }
    var directInput: Bool { session.directInput }
    func switchInput() { session.switchInput() }
}
