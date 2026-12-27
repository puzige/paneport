import AppKit
import Network
import SwiftUI

struct KnownMac: Identifiable, Codable, Hashable {
    let id: String  // peer certificate fingerprint
    let localID: String  // never inherit trust across local identities
    let name: String
    let address: String
    let canBrowse: Bool
    let canConnectHere: Bool
}

struct NearbyMac: Identifiable, Hashable {
    let id: String
    let name: String
}

struct PairingPrompt {
    let name: String
    let code: String
    let incoming: Bool
    var confirmed = false
}

@MainActor final class DeviceCenter: ObservableObject {
    static let shared = DeviceCenter()
    static let service = "_paneport-dev._tcp"
    static let localName = clean(Host.current().localizedName ?? "Mac")
    private static let storeKey = "paneport.approvedPeers.v1"
    private static let sharingKey = "paneport.sharingEnabledOnLaunch.v1"

    @Published private(set) var sharing = false
    @Published var message = ""
    @Published private(set) var nearby: [NearbyMac] = []
    @Published private(set) var devices: [KnownMac]
    @Published private(set) var pairing: PairingPrompt?
    @Published private(set) var busy = false
    @Published private(set) var scanning = false
    @Published private(set) var captureAllowed = false
    var presentRequest: () -> Bool = { true }
    var onRemoval: (String) -> Void = { _ in }

    private let defaults: UserDefaults
    private let port: NWEndpoint.Port
    private let announce: Bool
    private let captureAuthorized: () -> Bool
    private var identity: PeerIdentity?
    private var loading: Task<PeerIdentity, Error>?
    private var browser: NWBrowser?
    private var services: [String: NWEndpoint] = [:]
    private var found: [NearbyMac] = []
    private var listener: NWListener?
    @Published private(set) var opening = false
    private var shareGeneration = 0
    private var sharingError: String?
    private var links: [UUID: PeerLink] = [:]
    private let host: HostService
    private var waiting: PeerLink?
    private var pendingInvitation = false
    private weak var pendingLink: PeerLink?
    private var clientConfirmed = false
    private var nextPrompt = Date.distantPast
    var listeningPort: NWEndpoint.Port? { listener?.port }

    init(
        defaults: UserDefaults = .standard, identity: PeerIdentity? = nil,
        port: NWEndpoint.Port = 48747, announce: Bool = true,
        captureAuthorized: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
        host: HostService? = nil
    ) {
        self.host = host ?? HostService()
        self.captureAuthorized = captureAuthorized
        self.defaults = defaults
        self.identity = identity
        self.port = port
        self.announce = announce
        devices =
            (defaults.data(forKey: Self.storeKey).flatMap {
                try? JSONDecoder().decode([KnownMac].self, from: $0)
            } ?? []).filter { Self.validID($0.id) && Self.validID($0.localID) }
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private static func clean(_ raw: String) -> String {
        let safe = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        var name = String(safe).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 55 { name.removeLast() }
        return name.isEmpty ? "Mac" : name
    }

    private func load() async throws -> PeerIdentity {
        if let identity { return identity }
        let job = loading ?? Task.detached(priority: .userInitiated) { try PeerIdentity.load() }
        loading = job
        defer { loading = nil }
        do {
            let value = try await job.value
            identity = value
            syncNearby()
            return value
        } catch { throw PeerFailure.identity }
    }

    private func store() {
        if let data = try? JSONEncoder().encode(devices) { defaults.set(data, forKey: Self.storeKey) }
        syncNearby()
    }

    private func approved(_ id: String) -> KnownMac? {
        devices.first { $0.id == id && $0.localID == identity?.fingerprint }
    }

    private func save(_ link: PeerLink, name: String) throws {
        guard let id = link.peerID, let local = identity?.fingerprint, let address = link.address,
            !link.closed, id != local
        else { throw PeerFailure.transport }
        let old = approved(id)
        let mac = KnownMac(
            id: id, localID: local, name: Self.clean(name), address: address,
            canBrowse: !link.inbound || old?.canBrowse == true,
            canConnectHere: link.inbound || old?.canConnectHere == true)
        devices.removeAll { $0.id == id }
        devices.insert(mac, at: 0)
        store()
    }

    func forget(_ mac: KnownMac) {
        devices.removeAll { $0.id == mac.id }
        store()
        for link in Array(links.values) where link.peerID == mac.id { link.close() }
        host.revoke(peer: mac.id)
        onRemoval(mac.id)
    }

    func revokeBackgroundInput() { host.revokeInput() }
    func nativeInputWillChange() { host.nativeInputWillChange() }

    func refreshPermissions() { captureAllowed = CGPreflightScreenCaptureAccess() }
    func requestCapture() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        refreshPermissions()
        if !captureAllowed,
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        {
            NSWorkspace.shared.open(url)
        }
    }

    var needsNetworkPermission: Bool {
        message == Self.discoveryError || message == PeerFailure.localNetwork.localizedDescription
    }

    func isOnline(_ mac: KnownMac) -> Bool { services[mac.id] != nil }
    private func syncNearby() {
        nearby = found.filter { mac in
            mac.id != identity?.fingerprint && !devices.contains { $0.id == mac.id && $0.canBrowse }
        }
    }

    func discover() {
        browser?.cancel()
        services = [:]
        found = []
        syncNearby()
        scanning = true
        message = ""
        let scan = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: "local."), using: .tcp)
        browser = scan
        scan.stateUpdateHandler = { [weak self, weak scan] state in
            DispatchQueue.main.async {
                guard let self, let scan, self.browser === scan else { return }
                switch state {
                case .ready:
                    self.scanning = true
                    if self.message == Self.discoveryError { self.message = "" }
                case .failed, .waiting:
                    self.scanning = false
                    self.message = Self.discoveryError
                default: break
                }
            }
        }
        scan.browseResultsChangedHandler = { [weak self, weak scan] results, _ in
            DispatchQueue.main.async {
                guard let self, let scan, self.browser === scan else { return }
                var entries = [NearbyMac]()
                var map = [String: NWEndpoint]()
                for result in results {
                    guard case let .service(name, _, _, _) = result.endpoint,
                        case let .bonjour(txt) = result.metadata,
                        let id = txt["id"], Self.validID(id), map[id] == nil
                    else { continue }
                    map[id] = result.endpoint
                    entries.append(NearbyMac(id: id, name: Self.clean(name)))
                }
                self.services = map
                self.found = entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self.syncNearby()
            }
        }
        scan.start(queue: .main)
    }

    private static let discoveryError = "无法发现附近的 Mac。请在系统设置的“隐私与安全性 → 本地网络”中允许 Paneport 后刷新。"

    private func parameters(_ identity: PeerIdentity) -> NWParameters {
        let settings = identity.parameters()
        // Keep the same verified numeric address for the separate display session.
        (settings.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        return settings
    }

    private(set) var sharingEnabledOnLaunch: Bool {
        get { defaults.bool(forKey: Self.sharingKey) }
        set { defaults.set(newValue, forKey: Self.sharingKey) }
    }

    func restoreSharingIfNeeded() {
        if sharingEnabledOnLaunch { setSharing(true) }
    }

    // Quitting or losing the listener must preserve the user's choice.
    private func stopListener() {
        shareGeneration += 1
        opening = false
        listener?.cancel()
        listener = nil
        sharing = false
        for link in Array(links.values) where link.inbound { link.close() }
        host.stop()
    }

    private func sharingFailed(_ reason: String) {
        stopListener()
        sharingError = reason
        message = reason
    }

    func setSharing(_ enable: Bool) {
        if !enable {
            sharingEnabledOnLaunch = false
            if message == sharingError { message = "" }
            sharingError = nil
            stopListener()
            return
        }
        guard listener == nil, !opening else { return }
        opening = true
        sharingError = nil
        message = ""
        let generation = shareGeneration
        Task {
            do {
                let key = try await load()
                guard generation == shareGeneration else { return }
                let settings = parameters(key)
                settings.acceptLocalOnly = true
                if !announce { settings.requiredInterfaceType = .loopback }
                let server = try NWListener(using: settings, on: port)
                listener = server
                if announce {
                    server.service = NWListener.Service(
                        name: Self.localName, type: Self.service, domain: "local.",
                        txtRecord: NWTXTRecord(["id": key.fingerprint]))
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    DispatchQueue.main.async {
                        guard let self, let server, self.listener === server else { return }
                        switch state {
                        case .ready:
                            self.sharingEnabledOnLaunch = true
                            self.opening = false
                            self.sharing = true
                        case .failed, .waiting:
                            self.sharingFailed("无法开启共享，请检查本地网络权限或退出其他 Paneport 实例后重试。")
                        default: break
                        }
                    }
                }
                server.newConnectionHandler = { [weak self, weak server] connection in
                    DispatchQueue.main.async {
                        guard let self, let server, self.listener === server, self.sharing, self.links.count < 24
                        else {
                            connection.cancel()
                            return
                        }
                        self.accept(connection)
                    }
                }
                server.start(queue: .main)
            } catch {
                guard generation == shareGeneration else { return }
                sharingFailed((error as? PeerFailure)?.localizedDescription ?? "无法开启共享，请检查网络后重试。")
            }
        }
    }

    func stop() {
        stopListener()
        browser?.cancel()
        browser = nil
        scanning = false
        for link in Array(links.values) { link.close() }
    }

    private func track(_ link: PeerLink) {
        links[link.id] = link
        link.finished = { [weak self, weak link] in
            guard let self, let link else { return }
            self.links.removeValue(forKey: link.id)
            if self.waiting === link {
                self.resetPairing()
                self.message = link.deadlineError == .timeout ? "配对已超时，请重新发起。" : "配对已中断，请重试。"
            }
        }
    }

    private func outbound(_ target: NWEndpoint, _ key: PeerIdentity) -> PeerLink {
        let link = PeerLink(NWConnection(to: target, using: parameters(key)))
        track(link)
        return link
    }

    private func accept(_ connection: NWConnection) {
        let link = PeerLink(connection, inbound: true)
        track(link)
        Task {
            do {
                try await link.start()
                let request = try await link.receive()
                guard sharing, let id = link.peerID, id != identity?.fingerprint, link.address != nil else {
                    throw PeerFailure.transport
                }
                if request.op == "pair" {
                    guard !busy, waiting == nil, !pendingInvitation, Date() >= nextPrompt,
                        let name = request.name, presentRequest()
                    else {
                        try await link.send(PeerMessage(op: "busy"))
                        link.close()
                        return
                    }
                    nextPrompt = Date().addingTimeInterval(5)
                    begin(link, name: name)
                    try await link.send(PeerMessage(op: "compare", name: Self.localName))
                    let answer = try await link.receive()
                    guard answer.op == "confirm", waiting === link else { throw PeerFailure.declined }
                    clientConfirmed = true
                    completeInvitation()
                    // Continue reading while the user compares. A disconnect
                    // or cancel must not leave a grant behind on the host.
                    let ack = try await link.receive()
                    guard ack.op == "commit", sharing, waiting === link,
                        let prompt = pairing, prompt.confirmed
                    else { throw PeerFailure.declined }
                    try save(link, name: prompt.name)
                    resetPairing()
                    try await link.send(PeerMessage(op: "paired"))
                    link.close()
                    return
                }
                guard approved(id)?.canConnectHere == true else {
                    try await link.send(PeerMessage(op: "denied"))
                    link.close()
                    return
                }
                if request.op == "probe" {
                    // The system client handles its own login. Don't send a username.
                    if request.screen == true, request.name == "address" {
                        try await link.send(PeerMessage(op: "address"))
                        link.close()
                        return
                    }
                    // A desktop login needs only the approved host account.
                    // Window requests still enforce capture permission separately.
                    guard request.screen == true || captureAuthorized() else {
                        try await link.send(PeerMessage(op: "permission"))
                        link.close()
                        return
                    }
                    try await link.send(PeerMessage(op: "ready", user: NSUserName()))
                    link.close()
                    return
                }
                guard ["control", "frame", "stream"].contains(request.op) else { throw PeerFailure.malformed }
                if !captureAuthorized() {
                    try await link.send(PeerMessage(op: "permission"))
                    link.close()
                    return
                }
                let local = try host.open(
                    peer: id, kind: request.op, number: request.number ?? 0, pid: request.pid ?? 0)
                try await link.send(PeerMessage(op: "ready"))
                guard sharing, approved(id)?.canConnectHere == true else {
                    local.close()
                    throw PeerFailure.trust
                }
                link.relay(local)
            } catch { link.close() }
        }
    }

    // Bonjour metadata is a routing hint only. The certificate on the TLS
    // connection must match even during first contact through discovery.
    func pair(_ mac: NearbyMac) {
        guard let endpoint = services[mac.id] else {
            message = "设备已离线，请刷新后重试。"
            return
        }
        initiate(endpoint, expected: mac.id)
    }

    func pair(address: String) {
        let address = Endpoint(host: address, user: "mac")
        guard address.valid else {
            message = "请输入主机名或 IPv4 地址。"
            return
        }
        initiate(.hostPort(host: NWEndpoint.Host(address.host), port: port), expected: nil)
    }

    private func initiate(_ endpoint: NWEndpoint, expected: String?) {
        guard !busy, waiting == nil else { return }
        message = ""
        busy = true
        pendingInvitation = true
        Task {
            var current: PeerLink?
            do {
                let key = try await load()
                guard pendingInvitation else { return }
                let link = outbound(endpoint, key)
                current = link
                pendingLink = link
                link.awaitingPermission = { [weak self] in
                    self?.message = PeerFailure.localNetwork.localizedDescription
                }
                try await link.start()
                link.awaitingPermission = nil
                pendingLink = nil
                message = ""
                guard link.peerID != key.fingerprint, expected == nil || link.peerID == expected else {
                    throw PeerFailure.trust
                }
                try await link.send(PeerMessage(op: "pair", name: Self.localName))
                let reply = try await link.receive()
                guard reply.op == "compare", let name = reply.name, link.address != nil else {
                    throw PeerFailure.malformed
                }
                begin(link, name: name)
                let allowed = try await link.receive()
                guard allowed.op == "accepted", waiting === link, pairing?.confirmed == true else {
                    throw PeerFailure.declined
                }
                try await link.send(PeerMessage(op: "commit"))
                let result = try await link.receive()
                guard result.op == "paired", waiting === link else { throw PeerFailure.declined }
                try save(link, name: name)
                resetPairing()
                link.close()
            } catch {
                if pendingInvitation || waiting === current {
                    resetPairing()
                    message = (error as? PeerFailure ?? .transport).localizedDescription
                }
                current?.close()
            }
        }
    }

    private func begin(_ link: PeerLink, name: String) {
        pendingInvitation = false
        busy = false
        message = ""
        link.arm(90)
        waiting = link
        pairing = PairingPrompt(name: Self.clean(name), code: link.code, incoming: link.inbound)
    }

    func confirm() {
        guard let link = waiting, pairing?.confirmed == false else { return }
        pairing?.confirmed = true
        if link.inbound {
            completeInvitation()
        } else {
            Task {
                do { try await link.send(PeerMessage(op: "confirm")) } catch { link.close() }
            }
        }
    }

    private func completeInvitation() {
        guard let link = waiting, link.inbound, clientConfirmed, let prompt = pairing, prompt.confirmed else {
            return
        }
        Task {
            guard waiting === link else { return }
            do { try await link.send(PeerMessage(op: "accepted")) } catch { link.close() }
        }
    }

    func reject() {
        if let link = pendingLink {
            pendingLink = nil
            link.close()
            return
        }
        guard let link = waiting else { return }
        resetPairing()
        Task {
            try? await link.send(PeerMessage(op: "reject"))
            link.close()
        }
    }

    private func resetPairing() {
        pairing = nil
        busy = false
        pendingInvitation = false
        waiting = nil
        clientConfirmed = false
    }

    private func route(_ address: String) -> NWEndpoint {
        .hostPort(host: NWEndpoint.Host(address), port: port)
    }

    func resolve(_ mac: KnownMac) async throws -> Endpoint {
        guard let endpoint = try await probe(mac, .windows).endpoint else { throw PeerFailure.malformed }
        return endpoint
    }

    func screenEndpoint(_ mac: KnownMac) async throws -> Endpoint {
        guard let endpoint = try await probe(mac, .desktop).endpoint else { throw PeerFailure.screenAccount }
        return endpoint
    }

    func screenAddress(_ mac: KnownMac) async throws -> String {
        try await probe(mac, .address).address
    }

    private enum Probe { case windows, desktop, address }

    private func probe(_ mac: KnownMac, _ purpose: Probe) async throws -> (address: String, endpoint: Endpoint?) {
        try Task.checkCancellation()
        let key = try await load()
        try Task.checkCancellation()
        guard mac.localID == key.fingerprint, let saved = approved(mac.id), saved.canBrowse else {
            throw PeerFailure.trust
        }
        let link = outbound(services[mac.id] ?? route(saved.address), key)
        defer { link.close() }
        try await link.start()
        try Task.checkCancellation()
        guard link.peerID == mac.id, let address = link.address, approved(mac.id)?.canBrowse == true else {
            throw PeerFailure.trust
        }
        try await link.send(PeerMessage(op: "probe", name: purpose == .address ? "address" : nil,
                                        screen: purpose == .windows ? nil : true))
        let reply: PeerMessage?
        do { reply = try await link.receive() }
        catch PeerFailure.permission where purpose != .windows {
            // 0.2.1 checks peer approval before declining capture. This proves
            // the address, but does not provide an account for in-app login.
            reply = nil
        }
        try Task.checkCancellation()
        guard approved(mac.id)?.canBrowse == true else { throw PeerFailure.trust }
        guard let reply else { return (address, nil) }
        if purpose == .address, reply.op == "address" { return (address, nil) }
        guard reply.op == "ready", let user = reply.user else { throw PeerFailure.malformed }
        let endpoint = Endpoint(host: address, user: user, peerID: mac.id, alias: saved.name)
        guard endpoint.valid else { throw PeerFailure.malformed }
        if address != saved.address { try save(link, name: saved.name) }
        return (address, endpoint)
    }

    func open(_ endpoint: Endpoint, kind: String, number: UInt32 = 0, pid: Int32 = 0) throws -> LocalChannel {
        guard let key = identity, let id = endpoint.peerID, approved(id)?.canBrowse == true else {
            throw PeerFailure.trust
        }
        let link = outbound(route(endpoint.host), key)
        let (client, remote) = try LocalChannel.pair { [weak link] in
            Task { @MainActor in link?.close() }
        }
        Task {
            do {
                try await link.start()
                guard link.peerID == id, approved(id)?.canBrowse == true else { throw PeerFailure.trust }
                try await link.send(PeerMessage(op: kind, number: number, pid: pid))
                let reply = try await link.receive()
                guard reply.op == "ready", approved(id)?.canBrowse == true else { throw PeerFailure.trust }
                link.relay(remote)
            } catch {
                remote.close()
                link.close()
            }
        }
        return client
    }
}
