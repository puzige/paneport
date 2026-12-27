import Foundation
import Network

/// Inert replacement for the Chrome and screen capture host. Only a valid
/// control request yields a socket. The test owns the other end of each socket.
@MainActor final class HostService {
    static var opened = [String: LocalChannel]()
    static var requests = 0
    private var peers = Set<String>()

    func open(peer: String, kind: String, number: UInt32, pid: Int32) throws -> LocalChannel {
        Self.requests += 1
        guard kind == "control", number == 0, pid == 0 else { throw PeerFailure.malformed }
        revoke(peer: peer)
        let (relay, test) = try LocalChannel.pair {}
        Self.opened[peer] = test
        peers.insert(peer)
        return relay
    }

    func revokeInput() {}
    func nativeInputWillChange() {}

    func revoke(peer: String) {
        if peers.remove(peer) != nil { Self.opened.removeValue(forKey: peer)?.close() }
    }

    func stop() {
        for peer in peers { revoke(peer: peer) }
    }
}

@main @MainActor struct DeviceTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func wait(_ label: String, until ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while try !ready() {
            if .now >= deadline { throw Failure("Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func denied(_ action: () async throws -> Void) async throws {
        do { try await action() }
        catch PeerFailure.trust { return }
        throw Failure("Operation succeeded without mutual approval")
    }

    static func listen(_ server: DeviceCenter) async throws -> NWEndpoint.Port {
        server.setSharing(true)
        try await wait("loopback listener") { server.sharing && server.listeningPort != nil }
        return server.listeningPort!
    }

    static func checkSharingRestoration(_ identity: PeerIdentity, defaults: UserDefaults,
                                        other: UserDefaults) async throws {
        func make(_ port: NWEndpoint.Port = .any) -> DeviceCenter {
            DeviceCenter(defaults: defaults, identity: identity, port: port, announce: false)
        }
        func expectOffAfterRestart() throws {
            let next = make()
            next.restoreSharingIfNeeded()
            guard !next.sharingEnabledOnLaunch, !next.opening, !next.sharing else {
                throw Failure("Sharing restarted without an active preference")
            }
        }
        try expectOffAfterRestart()

        // Reserve a loopback port to simulate a failure without changing system permissions.
        let blocker = DeviceCenter(defaults: other, identity: identity, port: .any, announce: false)
        defer { blocker.setSharing(false) }
        let occupiedPort = try await listen(blocker)
        let blocked = make(occupiedPort)
        defer { blocked.stop() }
        blocked.setSharing(true)
        try await wait("failed first start") { !blocked.opening }
        guard !blocked.sharing, !blocked.message.isEmpty else { throw Failure("Expected a port conflict") }
        try expectOffAfterRestart()

        let first = make()
        first.setSharing(true)
        guard first.opening, !first.sharing, !make().sharingEnabledOnLaunch else {
            throw Failure("Sharing persisted before the listener was ready")
        }
        try await wait("first sharing attempt") { first.sharing && first.listeningPort != nil }
        first.stop()
        let restored = make()
        restored.restoreSharingIfNeeded()
        try await wait("restored sharing") { restored.sharing && restored.listeningPort != nil }
        restored.stop()

        let failed = make(occupiedPort)
        defer { failed.stop() }
        failed.restoreSharingIfNeeded()
        try await wait("failed restore") { !failed.opening }
        guard !failed.sharing, failed.listeningPort == nil, !failed.message.isEmpty,
              failed.sharingEnabledOnLaunch, make().sharingEnabledOnLaunch else {
            throw Failure("Restore failure lost the preference or reported sharing")
        }
        failed.setSharing(false)
        guard failed.message.isEmpty else { throw Failure("Stale restore failure") }
        try expectOffAfterRestart()

        _ = try await listen(first)
        first.stop()
        let cancelled = make()
        cancelled.restoreSharingIfNeeded()
        guard cancelled.opening, !cancelled.sharing else { throw Failure("Restore not pending") }
        cancelled.setSharing(false)
        try expectOffAfterRestart()

        _ = try await listen(first)
        first.setSharing(false)
        guard !first.sharing, first.listeningPort == nil, !cancelled.sharing,
              !cancelled.opening, cancelled.listeningPort == nil else {
            throw Failure("Cancelled or stopped listener remained active")
        }
        try expectOffAfterRestart()
    }

    static func invite(_ client: DeviceCenter, _ server: DeviceCenter) async throws {
        client.pair(address: "127.0.0.1")
        try await wait("both pairing prompts") { client.pairing != nil && server.pairing != nil }
        guard let a = client.pairing, let b = server.pairing, a.code == b.code, a.code.count == 6,
              !a.incoming, b.incoming, !a.confirmed, !b.confirmed else {
            throw Failure("Mismatched comparison codes or roles")
        }
    }

    // Verify that the server, not just the client's UI, denies unpaired access.
    static func checkUnpaired(_ identity: PeerIdentity, _ port: NWEndpoint.Port,
                              request: PeerMessage = PeerMessage(op: "control")) async throws {
        let link = PeerLink(NWConnection(host: "127.0.0.1", port: port, using: identity.parameters()))
        defer { link.close() }
        try await link.start()
        try await link.send(request)
        try await denied { _ = try await link.receive() }
    }

    // A 0.2.1 host ignores the new flag and requires capture for every probe.
    static func checkLegacyHost(_ host: PeerIdentity, viewer: PeerIdentity,
                                defaults: UserDefaults, remote: KnownMac) async throws {
        let params = host.parameters()
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        params.acceptLocalOnly = true
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params, on: .any)
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            Task { @MainActor in
                let link = PeerLink(connection, inbound: true)
                defer { link.close() }
                try await link.start()
                guard link.peerID == viewer.fingerprint, try await link.receive().op == "probe" else { return }
                try await link.send(PeerMessage(op: "permission"))
            }
        }
        var ready = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { Task { @MainActor in ready = true } }
        }
        listener.start(queue: .main)
        try await wait("legacy host") { ready && listener.port != nil }
        let client = DeviceCenter(defaults: defaults, identity: viewer, port: listener.port!, announce: false)
        defer { client.stop() }
        do {
            _ = try await client.screenEndpoint(remote)
            throw Failure("Legacy host without an account allowed screen login")
        } catch PeerFailure.screenAccount {}
        guard try await client.screenAddress(remote) == "127.0.0.1" else {
            throw Failure("Legacy host refused an approved address-only probe")
        }
    }

    static func disconnectBeforeCommit(_ server: DeviceCenter, _ identity: PeerIdentity) async throws {
        let port = try await listen(server)
        defer { server.stop() }
        let link = PeerLink(NWConnection(host: "127.0.0.1", port: port, using: identity.parameters()))
        defer { link.close() }
        try await link.start()
        try await link.send(PeerMessage(op: "pair", name: "Test viewer"))
        guard try await link.receive().op == "compare", server.pairing?.code == link.code else {
            throw Failure("Missing comparison before commit")
        }
        try await link.send(PeerMessage(op: "confirm"))
        server.confirm()
        guard try await link.receive().op == "accepted", server.devices.isEmpty else {
            throw Failure("Host granted access before commit")
        }
        try await checkUnpaired(identity, port)
        link.close()
        try await wait("cancel before commit") { server.pairing == nil }
        guard server.devices.isEmpty else { throw Failure("Uncommitted approval survived disconnect") }
    }

    // Nonblocking reads let PeerLink's MainActor callbacks run during I/O.
    // A nil expectation specifically requires EOF, not just a lack of bytes.
    static func read(_ channel: LocalChannel, expecting expected: Data?) async throws {
        var buffer = [UInt8](repeating: 0, count: 256)
        var received = Data()
        try await wait(expected == nil ? "control EOF" : "control bytes") {
            let count = recv(channel.read.fileDescriptor, &buffer, buffer.count, MSG_DONTWAIT)
            if count < 0 && (errno == EAGAIN || errno == EINTR) { return false }
            if count == 0 && expected == nil { return true }
            guard count > 0, let expected else { throw Failure("Unexpected control data or closure") }
            received.append(contentsOf: buffer.prefix(count))
            guard expected.starts(with: received) else { throw Failure("Corrupt control data") }
            return received == expected
        }
    }

    static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        let names = (0..<3).map { _ in "io.paneport.tests." + UUID().uuidString }
        let stores = names.map { UserDefaults(suiteName: $0)! }
        defer { for (name, store) in zip(names, stores) { store.removePersistentDomain(forName: name) } }
        let host = try PeerIdentity.ephemeral()
        let a = try PeerIdentity.ephemeral()
        let b = try PeerIdentity.ephemeral()
        func server(capture: Bool = true) -> DeviceCenter {
            DeviceCenter(defaults: stores[0], identity: host, port: .any, announce: false, captureAuthorized: { capture })
        }
        func client(_ key: PeerIdentity, _ port: NWEndpoint.Port, _ store: Int) -> DeviceCenter {
            DeviceCenter(defaults: stores[store], identity: key, port: port, announce: false, captureAuthorized: { true })
        }

        try await checkSharingRestoration(host, defaults: stores[0], other: stores[1])

        // Exercise both refusal directions and withdrawal of an already sent
        // confirmation. A second network round trip lets the first message arrive.
        enum Refusal: String, CaseIterable { case requester, host, withdraw }
        for reason in Refusal.allCases {
            let first = server()
            defer { first.stop() }
            let firstPort = try await listen(first)
            let declining = client(b, firstPort, 2)
            defer { declining.stop() }
            try await invite(declining, first)
            let confirming = reason == .requester ? first : declining
            confirming.confirm()
            try await checkUnpaired(b, firstPort)
            guard confirming.pairing?.confirmed == true, first.devices.isEmpty, declining.devices.isEmpty else {
                throw Failure("One-sided confirmation granted trust")
            }
            (reason == .host ? first : declining).reject()
            try await wait("pairing refusal (\(reason.rawValue))") { declining.pairing == nil && first.pairing == nil }
            guard first.devices.isEmpty, declining.devices.isEmpty, !first.busy, !declining.busy else {
                throw Failure("Pairing refusal left a device or invitation")
            }
        }

        try await disconnectBeforeCommit(server(), b)

        // Recreate the listener on a fresh port to test restored state without
        // weakening the production interval between incoming pairing requests.
        let second = server(capture: false)
        defer { second.stop() }
        let secondPort = try await listen(second)
        let initiating = client(a, secondPort, 1)
        defer { initiating.stop() }
        try await invite(initiating, second)
        initiating.confirm()
        try await checkUnpaired(a, secondPort)
        try await checkUnpaired(a, secondPort, request: PeerMessage(op: "probe", screen: true))
        let addressProbe = PeerMessage(op: "probe", name: "address", screen: true)
        try await checkUnpaired(a, secondPort, request: addressProbe)
        guard initiating.pairing?.confirmed == true, second.devices.isEmpty, initiating.devices.isEmpty,
              HostService.requests == 0 else { throw Failure("One-sided client confirmation granted trust") }
        second.confirm()
        try await wait("mutual confirmation") { initiating.devices.count == 1 && second.devices.count == 1 }
        let remote = initiating.devices[0], viewer = second.devices[0]
        guard remote.id == host.fingerprint, remote.localID == a.fingerprint, remote.canBrowse,
              !remote.canConnectHere, viewer.id == a.fingerprint, viewer.localID == host.fingerprint,
              !viewer.canBrowse, viewer.canConnectHere else { throw Failure("Incorrect pairing roles") }
        try await denied { _ = try await second.resolve(viewer) }
        try await denied { _ = try await second.screenEndpoint(viewer) }
        try await denied { _ = try await second.screenAddress(viewer) }
        do {
            _ = try await initiating.resolve(remote)
            throw Failure("Window access without capture permission")
        } catch PeerFailure.permission {}
        let desktop = try await initiating.screenEndpoint(remote)
        guard desktop.host == "127.0.0.1", desktop.user == NSUserName(), desktop.peerID == host.fingerprint,
              desktop.alias == remote.name, desktop.valid, HostService.requests == 0 else {
            throw Failure("Invalid screen endpoint or unexpected window channel")
        }
        guard try await initiating.screenAddress(remote) == desktop.host else {
            throw Failure("Address-only probe returned the wrong host")
        }
        let addressLink = PeerLink(NWConnection(host: "127.0.0.1", port: secondPort, using: a.parameters()))
        defer { addressLink.close() }
        try await addressLink.start()
        try await addressLink.send(addressProbe)
        let addressReply = try await addressLink.receive()
        guard addressReply.op == "address", addressReply.user == nil else {
            throw Failure("Address-only probe disclosed an account")
        }
        // A desktop probe must not upgrade access to Chrome, even if the
        // caller attaches the same flag to a window operation.
        let blocked = PeerLink(NWConnection(host: "127.0.0.1", port: secondPort, using: a.parameters()))
        defer { blocked.close() }
        try await blocked.start()
        try await blocked.send(PeerMessage(op: "control", screen: true))
        do {
            _ = try await blocked.receive()
            throw Failure("Screen flag granted control without capture permission")
        } catch PeerFailure.permission {}
        guard HostService.requests == 0 else { throw Failure("Unexpected host request") }
        let cancelled = Task { try await initiating.screenEndpoint(remote) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure("Cancelled request returned a screen endpoint")
        } catch is CancellationError {}
        initiating.stop()
        second.stop()
        try await checkLegacyHost(host, viewer: a, defaults: stores[1], remote: remote)

        let sharing = server()
        defer { sharing.stop() }
        let port = try await listen(sharing)
        let viewerA = client(a, port, 1)
        let viewerB = client(b, port, 2)
        defer { viewerA.stop(); viewerB.stop() }
        guard sharing.devices == [viewer], viewerA.devices == [remote], viewerB.devices.isEmpty else {
            throw Failure("Stored pairings did not survive a restart")
        }
        let wrongIdentity = client(b, port, 1)
        defer { wrongIdentity.stop() }
        try await denied { _ = try await wrongIdentity.resolve(remote) }
        try await denied { _ = try await wrongIdentity.screenEndpoint(remote) }
        try await denied { _ = try await wrongIdentity.screenAddress(remote) }
        let replacement = DeviceCenter(defaults: stores[0], identity: b, port: .any, announce: false, captureAuthorized: { true })
        defer { replacement.stop() }
        let rerouted = client(a, try await listen(replacement), 1)
        defer { rerouted.stop() }
        try await denied { _ = try await rerouted.resolve(remote) }
        try await denied { _ = try await rerouted.screenEndpoint(remote) }
        try await denied { _ = try await rerouted.screenAddress(remote) }
        let endpoint = try await viewerA.resolve(remote)
        guard endpoint.host == "127.0.0.1", endpoint.peerID == host.fingerprint, endpoint.valid,
              try await viewerA.screenEndpoint(remote) == endpoint,
              try await viewerA.screenAddress(remote) == endpoint.host, HostService.requests == 0 else {
            throw Failure("Resolved the wrong endpoint")
        }
        try await invite(viewerB, sharing)
        sharing.confirm()
        viewerB.confirm()
        try await wait("second viewer") { viewerB.devices.count == 1 && sharing.devices.count == 2 }

        let invalid = try viewerA.open(endpoint, kind: "control", number: 1)
        defer { invalid.close() }
        try await read(invalid, expecting: nil)
        guard HostService.requests == 1, HostService.opened.isEmpty else { throw Failure("Invalid control accepted") }
        let local = try viewerA.open(endpoint, kind: "control")
        defer { local.close() }
        try await wait("host control socket") { HostService.opened[a.fingerprint] != nil }
        let other = HostService.opened[a.fingerprint]!
        let request = Data("list\n".utf8), reply = Data("窗口 1\n".utf8)
        try local.write!.write(contentsOf: request)
        try await read(other, expecting: request)
        try other.write!.write(contentsOf: reply)
        try await read(local, expecting: reply)

        var removed: String?
        sharing.onRemoval = { removed = $0 }
        sharing.forget(viewer)
        try await read(local, expecting: nil)
        guard removed == a.fingerprint, HostService.opened.isEmpty,
              server().devices.map(\.id) == [b.fingerprint] else { throw Failure("Revocation not persisted") }
        try await denied { _ = try await viewerA.resolve(remote) }
        try await denied { _ = try await viewerA.screenEndpoint(remote) }
        try await denied { _ = try await viewerA.screenAddress(remote) }
        try await checkUnpaired(a, port)
        let stale = try viewerA.open(endpoint, kind: "control")
        defer { stale.close() }
        try await read(stale, expecting: nil)
        guard HostService.requests == 2 else { throw Failure("Revoked peer reached the host") }
        _ = try await viewerB.resolve(viewerB.devices[0])
        viewerA.forget(remote)
        try await denied { _ = try await viewerA.screenEndpoint(remote) }
        try await denied { _ = try await viewerA.screenAddress(remote) }
        try await denied { _ = try viewerA.open(endpoint, kind: "control") }
        print("Sharing restoration, pairing, screen authentication, refusal, saved permissions, control relay and selective revocation passed")
    }
}
