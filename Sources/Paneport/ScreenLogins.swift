import CryptoKit
import Foundation

// An address, display name or username alone never authorizes automatic login.
// Check the pairing and the current remote account again before connecting.
struct ScreenLoginID: Equatable, Sendable {
    let peer: String
    let account: String

    init?(_ endpoint: Endpoint, localID: String) {
        guard endpoint.valid, let id = endpoint.peerID, id != localID,
              [id, localID].allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) })
        else { return nil }
        peer = id
        let scope = Data((localID + ":" + id + ":" + endpoint.user).utf8)
        account = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
    }
}

protocol ScreenSecretStorage {
    func read(_ account: String) throws -> String?
    func save(_ value: String, account: String) throws
    func remove(_ account: String) throws
}

struct EncryptedScreenSecrets: ScreenSecretStorage {
    let directory: URL?

    private func name(_ account: String) throws -> String {
        guard account.utf8.count == 64, account.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw LocalRecords.Failure.unsafePath }
        return "login-" + account
    }

    func read(_ account: String) throws -> String? {
        let store = try LocalRecords(directory: directory)
        let key = try name(account)
        guard let data = try store.read(key) else { return nil }
        var plain = try store.unseal(data, name: key)
        defer { plain.resetBytes(in: 0..<plain.count) }
        guard let value = String(data: plain, encoding: .utf8), !value.isEmpty
        else { throw LocalRecords.Failure.invalid }
        return value
    }

    func save(_ value: String, account: String) throws {
        guard !value.isEmpty else { throw LocalRecords.Failure.invalid }
        let store = try LocalRecords(directory: directory)
        let key = try name(account)
        var plain = Data(value.utf8)
        defer { plain.resetBytes(in: 0..<plain.count) }
        let record = try store.seal(plain, name: key)
        try store.write(record, name: key)
    }

    func remove(_ account: String) throws {
        try LocalRecords(directory: directory).remove(name(account))
    }
}

// Serialize reads, saves and revocations across disconnects.
final class ScreenLogins: @unchecked Sendable {
    static var canPersist: Bool { SecureEnclave.isAvailable }
    private let queue = DispatchQueue(label: "io.paneport.app.screen-logins")
    private let storage: ScreenSecretStorage
    private let defaults: UserDefaults
    // Only protect the opt-in marker, never hold this lock during disk or encryption work.
    private let lock = NSLock()
    private var generations: [String: Int] = [:]

    init(defaults: UserDefaults = .standard, storage: ScreenSecretStorage? = nil) {
        self.defaults = defaults
        self.storage = storage ?? EncryptedScreenSecrets(directory: nil)
    }

    private func key(_ peer: String) -> String { "paneport.savedLogin.v2." + peer }

    func hasRecord(_ peer: String) -> Bool { defaults.string(forKey: key(peer)) != nil }
    func matches(_ id: ScreenLoginID) -> Bool { defaults.string(forKey: key(id.peer)) == id.account }

    func read(_ id: ScreenLoginID) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard matches(id) else { continuation.resume(returning: nil); return }
                do {
                    let value = try storage.read(id.account)
                    if value == nil { defaults.removeObject(forKey: key(id.peer)) }
                    continuation.resume(returning: matches(id) ? value : nil)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func save(_ value: String, for id: ScreenLoginID, completion: @escaping @MainActor (Bool) -> Void) {
        let generation = lock.withLock { generations[id.peer] }
        queue.async { [self] in
            guard lock.withLock({ generations[id.peer] == generation }) else {
                DispatchQueue.main.async { completion(true) }
                return
            }
            do {
                let old = defaults.string(forKey: key(id.peer))
                if let old, old != id.account {
                    try storage.remove(old)
                    defaults.removeObject(forKey: key(id.peer))
                }
                try storage.save(value, account: id.account)
                let revoked = lock.withLock {
                    guard generations[id.peer] == generation else { return true }
                    defaults.set(id.account, forKey: key(id.peer))
                    return false
                }
                if revoked { try storage.remove(id.account) }
                DispatchQueue.main.async { completion(true) }
            } catch { DispatchQueue.main.async { completion(false) } }
        }
    }

    func forget(_ peer: String, completion: @escaping @MainActor (Bool) -> Void) {
        // Revoke immediately, even if an earlier write is waiting for macOS.
        let previous = lock.withLock {
            generations[peer, default: 0] &+= 1
            let entry = key(peer)
            let old = defaults.string(forKey: entry)
            defaults.removeObject(forKey: entry)
            return old
        }
        queue.async { [self] in
            guard let old = previous else {
                DispatchQueue.main.async { completion(true) }
                return
            }
            do {
                try storage.remove(old)
                DispatchQueue.main.async { completion(true) }
            } catch { DispatchQueue.main.async { completion(false) } }
        }
    }
}
