import CoreGraphics
import Security
import Foundation

private final class FakeSecrets: ScreenSecretStorage {
    enum Failure: Error { case denied }
    var values = [String: String]()
    var reads = 0
    var denied = false
    var beforeSave: (() -> Void)?

    func read(_ account: String) throws -> String? {
        reads += 1
        if denied { throw Failure.denied }
        return values[account]
    }

    func save(_ value: String, account: String) throws {
        if denied { throw Failure.denied }
        beforeSave?()
        values[account] = value
    }

    func remove(_ account: String) throws {
        if denied { throw Failure.denied }
        values.removeValue(forKey: account)
    }
}

@main @MainActor struct ScreenLoginTests {
    static func check(_ condition: Bool, line: UInt = #line) {
        precondition(condition, line: line)
    }

    static func checkVault(password: String, id: ScreenLoginID, changed: ScreenLoginID) throws {
        // Use a separate test-only folder and fresh hardware-bound keys.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = EncryptedScreenSecrets(directory: root)
        if ScreenLogins.canPersist {
            try vault.save(password, account: id.account)
            let fresh = EncryptedScreenSecrets(directory: root)
            check(try fresh.read(id.account) == password)
            let key = "login-" + id.account
            let records = try LocalRecords(directory: root)
            let bytes = try records.read(key)!
            check(bytes.range(of: Data(password.utf8)) == nil)
            try records.write(bytes, name: "login-" + changed.account)
            do {
                _ = try vault.read(changed.account)
                preconditionFailure("A ciphertext must be bound to its account")
            } catch {}
            let replacement = UUID().uuidString
            try fresh.save(replacement, account: id.account)
            check(try vault.read(id.account) == replacement)
            try vault.remove(id.account)
            check(try fresh.read(id.account) == nil)
            print("Secure Enclave login encryption, account binding, replacement and deletion passed")
        } else {
            do {
                try vault.save(password, account: id.account)
                preconditionFailure("Never fall back to a software key or plaintext")
            } catch LocalRecords.Failure.unavailable {}
            check(!FileManager.default.fileExists(atPath: root.path))
            print("Secure Enclave unavailable, login storage correctly disabled")
        }
    }

    static func main() async throws {
        let suite = "io.paneport.tests.logins." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = FakeSecrets()
        let logins = ScreenLogins(defaults: defaults, storage: secrets)
        let local = String(repeating: "a", count: 64)
        let peer = String(repeating: "b", count: 64)
        let other = String(repeating: "c", count: 64)
        let password = UUID().uuidString + "密碼"
        let endpoint = Endpoint(host: "test.local", user: "viewer", peerID: peer)
        let id = ScreenLoginID(endpoint, localID: local)!
        let moved = ScreenLoginID(Endpoint(host: "new.local", user: "viewer", peerID: peer), localID: local)!
        let changed = ScreenLoginID(Endpoint(host: "test.local", user: "other", peerID: peer), localID: local)!
        let different = ScreenLoginID(Endpoint(host: "test.local", user: "viewer", peerID: other), localID: local)!
        let reset = ScreenLoginID(endpoint, localID: other)!
        check(ScreenLoginID(Endpoint(host: "test.local", user: "viewer"), localID: local) == nil)
        check(ScreenLoginID(endpoint, localID: peer) == nil)
        check(ScreenLoginID(endpoint, localID: "invalid") == nil)

        func save(_ target: ScreenLoginID) async -> Bool {
            await withCheckedContinuation { result in
                logins.save(password, for: target) { result.resume(returning: $0) }
            }
        }
        func forget() async -> Bool {
            await withCheckedContinuation { result in
                logins.forget(peer) { result.resume(returning: $0) }
            }
        }

        do {
            try checkVault(password: password, id: id, changed: changed)
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain
                && error.code == errSecInteractionNotAllowed
                && (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true {
            print("SKIP hardware login round trip while locked: Secure Enclave refused access")
        }

        secrets.denied = true
        check(try await logins.read(id) == nil && secrets.reads == 0)
        check(await save(id) == false && !logins.hasRecord(peer))
        secrets.denied = false
        check(await save(id) && logins.matches(id))
        let prefs = defaults.persistentDomain(forName: suite) as? [String: String]
        check(prefs?.count == 1 && prefs?.values.first == id.account && prefs?.keys.first?.contains(password) == false)

        let restored = ScreenLogins(defaults: UserDefaults(suiteName: suite)!, storage: secrets)
        for mismatch in [changed, different, reset] {
            check(try await restored.read(mismatch) == nil && secrets.reads == 0)
        }
        check(try await restored.read(moved) == password && secrets.reads == 1)
        secrets.denied = true
        do {
            _ = try await restored.read(id)
            preconditionFailure("A denied read must report failure")
        } catch FakeSecrets.Failure.denied {}
        check(restored.matches(id))
        secrets.denied = false
        secrets.values.removeAll()
        check(try await restored.read(id) == nil && !restored.hasRecord(peer))

        check(await save(id))
        check(await save(changed))
        check(secrets.values == [changed.account: password] && !logins.matches(id))
        check(await forget() && secrets.values.isEmpty && !logins.hasRecord(peer))

        // Queue revocation before the save callback, as when immediately unpairing.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            logins.save(password, for: id) { check($0) }
            logins.forget(peer) { check($0); done.resume() }
        }
        check(secrets.values.isEmpty && !logins.hasRecord(peer))

        check(await save(id))
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        secrets.beforeSave = { started.signal(); resume.wait() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            logins.save(password, for: id) { check($0) }
            check(started.wait(timeout: .now() + 3) == .success)
            logins.forget(peer) { check($0); done.resume() }
            check(!logins.hasRecord(peer))
            resume.signal()
        }
        check(secrets.values.isEmpty && !logins.hasRecord(peer))
        secrets.beforeSave = nil
        check(await save(id))
        secrets.denied = true
        check(await forget() == false && !logins.hasRecord(peer))
        secrets.denied = false
        let reads = secrets.reads
        check(try await logins.read(id) == nil && secrets.reads == reads)
        print("Screen login opt-in, identity scope, recovery and revocation passed")
    }
}
