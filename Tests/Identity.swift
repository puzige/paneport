import CoreGraphics
import CryptoKit
import Foundation
import Network
import Security

/// Use a real loopback connection and a private, disposable record directory.
@main struct IdentityTest {
    static func persistentIdentity() throws -> PeerIdentity {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = try LocalRecords(directory: root)
        let created = try PeerIdentity.load(from: records)
        let a = try PeerIdentity.load(from: records)
        precondition(a.fingerprint == created.fingerprint)
        let stored = try records.read("device-identity")!
        if SecureEnclave.isAvailable {
            precondition(stored.range(of: Data("PRIVATE KEY".utf8)) == nil)
        }
        let other = Data([1, 2, 3])
        let replaced = try records.write(other, name: "device-identity", replace: false)
        precondition(!replaced)
        let original = try records.read("device-identity")
        precondition(original == stored)
        try records.write(other, name: "device-identity")
        do {
            _ = try PeerIdentity.load(from: records)
            preconditionFailure("A damaged identity must not silently change trust")
        } catch {}
        let intact = try records.read("device-identity")
        precondition(intact == other)
        let permissions = try FileManager.default.attributesOfItem(atPath: root.path)
        precondition(permissions[.posixPermissions] as? Int == 0o700)
        let file = root.appendingPathComponent("device-identity")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        precondition(attributes[.posixPermissions] as? Int == 0o600)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        do {
            _ = try records.read("alias")
            preconditionFailure("Symbolic links must not be opened")
        } catch {}
        print("Private identity reload, exclusive create, permissions and corruption checks passed")
        return a
    }

    static func main() throws {
        let a: PeerIdentity
        do {
            a = try persistentIdentity()
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain
                && error.code == errSecInteractionNotAllowed
                && (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true {
            print("SKIP identity reload while locked: Secure Enclave refused access. Testing ephemeral mTLS.")
            a = try PeerIdentity.ephemeral()
        }
        let b = try PeerIdentity.ephemeral()
        precondition(a.fingerprint != b.fingerprint)
        for device in [a, b] {
            precondition(device.fingerprint.utf8.count == 64)
            precondition(device.fingerprint.allSatisfy { "0123456789abcdef".contains($0) })
        }
        let first = try Trial().run(server: a, client: b)
        let second = try Trial().run(server: b, client: a)
        // Six decimal digits can coincide. Retry once before reporting a
        // constant pairing code across independent handshakes.
        if first == second {
            let third = try Trial().run(server: a, client: b)
            precondition(first != third)
        }
        _ = try Trial().run(server: a, client: nil)
        print("Mutual TLS, peer fingerprints, pairing codes and missing-certificate rejection passed")
    }

    final class Trial: @unchecked Sendable {
        private let queue = DispatchQueue(label: "io.paneport.tests.loopback")
        private let finished = DispatchSemaphore(value: 0)
        private var outgoing: NWConnection?
        private var incoming: NWConnection?
        private var codes: [String] = []

        func run(server: PeerIdentity, client: PeerIdentity?) throws -> String? {
            let parameters = server.parameters()
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [self] connection in
                incoming = connection
                connection.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        guard let client else { fatalError("Admitted client without certificate") }
                        check(connection, expected: client)
                    case .failed(let error):
                        guard client == nil, case .tls = error else { fatalError("Server failed: \(error)") }
                        finished.signal()
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    let connection = NWConnection(host: "127.0.0.1", port: listener.port!,
                        using: client?.parameters() ?? withoutCertificate(expected: server))
                    outgoing = connection
                    precondition(PeerIdentity.peer(connection) == nil)
                    connection.stateUpdateHandler = { [self] state in
                        switch state {
                        case .ready:
                            if client != nil { check(connection, expected: server) }
                        case .failed(let error):
                            if client != nil { fatalError("Client failed: \(error)") }
                        default: break
                        }
                    }
                    connection.start(queue: queue)
                case .failed(let error): fatalError("Listener failed: \(error)")
                default: break
                }
            }
            listener.start(queue: queue)
            precondition(finished.wait(timeout: .now() + 10) == .success, "Loopback timed out")
            return queue.sync {
                outgoing?.cancel()
                incoming?.cancel()
                listener.cancel()
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                return codes.first
            }
        }

        private func check(_ connection: NWConnection, expected: PeerIdentity) {
            guard let info = PeerIdentity.peer(connection) else { fatalError("Missing TLS peer information") }
            precondition(info.fingerprint == expected.fingerprint)
            precondition(info.code.utf8.count == 6 && info.code.allSatisfy { "0123456789".contains($0) })
            codes.append(info.code)
            if codes.count == 2 {
                precondition(codes[0] == codes[1])
                finished.signal()
            }
        }

        private func withoutCertificate(expected: PeerIdentity) -> NWParameters {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_challenge_block(tls.securityProtocolOptions, { _, reply in reply(nil) }, queue)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, reference, reply in
                let trust = sec_trust_copy_ref(reference).takeRetainedValue()
                guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                      let leaf = chain.first else { reply(false); return }
                let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                reply(digest.map { String(format: "%02x", $0) }.joined() == expected.fingerprint)
            }, queue)
            return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        }
    }
}
