import CryptoKit
import Foundation
import Security

/// The only on-disk secrets used by Paneport. Each file has its own key.
/// The Secure Enclave holds the private key. Its opaque, device-bound
/// representation is stored beside the ciphertext. The same unlocked account
/// can open the record without a prompt; this does not isolate same-user apps.
struct LocalRecords {
    enum Failure: Error { case unsafePath, inaccessible, invalid, unavailable }
    private struct Envelope: Codable {
        let wrappedKey: Data
        let encapsulatedKey: Data
        let ciphertext: Data
    }
    private static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    private static let limit = 256 * 1024
    private let directory: URL

    init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
        } else {
            guard let bundle = Bundle.main.bundleIdentifier, !bundle.isEmpty,
                  !bundle.contains("/"), bundle != ".", bundle != ".." else { throw Failure.unsafePath }
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
            self.directory = support.appendingPathComponent(bundle + ".local-v1", isDirectory: true)
        }
    }

    private func withDirectory<T>(_ body: (Int32) throws -> T) throws -> T {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw Failure.inaccessible }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafePath }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            throw Failure.unsafePath
        }
        return try body(fd)
    }

    private func validate(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 128,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { throw Failure.unsafePath }
    }

    func read(_ name: String) throws -> Data? {
        try validate(name)
        return try withDirectory { dir in
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 && errno == ENOENT { return nil }
            guard fd >= 0 else { throw Failure.inaccessible }
            let file = FileHandle(fileDescriptor: fd)
            defer { try? file.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0,
                  st.st_mode & S_IFMT == S_IFREG, (1...Self.limit).contains(Int(st.st_size)),
                  let bytes = try file.read(upToCount: Self.limit + 1), bytes.count == st.st_size
            else { throw Failure.invalid }
            return bytes
        }
    }

    /// Publish only a fully written record. Device identity creation uses
    /// RENAME_EXCL so a concurrent first run never replaces a paired key.
    @discardableResult
    func write(_ bytes: Data, name: String, replace: Bool = true) throws -> Bool {
        try validate(name)
        guard (1...Self.limit).contains(bytes.count) else { throw Failure.invalid }
        return try withDirectory { dir in
            let temp = "." + UUID().uuidString
            let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.inaccessible }
            defer { unlinkat(dir, temp, 0) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: bytes)
            try file.synchronize()
            try file.close()
            if renameatx_np(dir, temp, dir, name, replace ? 0 : UInt32(RENAME_EXCL)) != 0 {
                if !replace && errno == EEXIST { return false }
                throw Failure.inaccessible
            }
            return true
        }
    }

    func remove(_ name: String) throws {
        try validate(name)
        try withDirectory { dir in
            if unlinkat(dir, name, 0) != 0 && errno != ENOENT { throw Failure.inaccessible }
        }
    }

    private func context(_ name: String) -> Data {
        Data(("Paneport Local v1/" + directory.lastPathComponent + "/" + name).utf8)
    }

    func seal(_ bytes: Data, name: String) throws -> Data {
        guard SecureEnclave.isAvailable, let policy = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage], nil)
        else { throw Failure.unavailable }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: policy)
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: Self.suite, info: context(name))
        let record = Envelope(wrappedKey: key.dataRepresentation,
            encapsulatedKey: sender.encapsulatedKey, ciphertext: try sender.seal(bytes))
        return try JSONEncoder().encode(record)
    }

    func unseal(_ bytes: Data, name: String) throws -> Data {
        let record = try JSONDecoder().decode(Envelope.self, from: bytes)
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: record.wrappedKey)
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: Self.suite,
            info: context(name), encapsulatedKey: record.encapsulatedKey)
        return try recipient.open(record.ciphertext)
    }
}
