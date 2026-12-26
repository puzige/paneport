import CryptoKit
import Foundation
import Network
import Security

/// The TLS peer first proves possession of a device key. The caller must then
/// match its fingerprint against a saved pairing before accepting any work.
final class PeerIdentity: @unchecked Sendable {
    private let identity: sec_identity_t
    let fingerprint: String
    private static let verification = DispatchQueue(label: "io.paneport.app.tls")
    private enum Failure: Error { case generation, invalidIdentity, keychain(OSStatus) }
    private static let secretLength = 32

    /// Use the local login keychain. A denied read or broken record must never
    /// silently replace a previously paired identity. Call off the main thread.
    static func load() throws -> PeerIdentity {
        let record: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.paneport.app.device-identity",
            kSecAttrAccount as String: "v1",
            kSecAttrSynchronizable as String: false
        ]
        var query = record
        query[kSecReturnData as String] = true
        func read() throws -> PeerIdentity? {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw Failure.keychain(status) }
            guard let data = result as? Data else { throw Failure.invalidIdentity }
            return try PeerIdentity(archive: data)
        }
        if let saved = try read() { return saved }
        let archive = try makeArchive()
        let device = try PeerIdentity(archive: archive)
        var item = record
        item[kSecValueData as String] = archive
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem, let saved = try read() { return saved }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        return device
    }

    static func ephemeral() throws -> PeerIdentity {
        try PeerIdentity(archive: makeArchive())
    }

    private static func openssl(_ arguments: [String], input: Data, password: String? = nil) throws -> Data {
        let process = Process()
        let source = Pipe(), sink = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = arguments
        process.standardInput = source
        process.standardOutput = sink
        // The exporter needs two separate inputs. Pass the short, one-use
        // archive passphrase on a read-only pipe in place of diagnostic fd 2.
        let passphrase = Pipe()
        if let password {
            try passphrase.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
            try passphrase.fileHandleForWriting.close()
            process.standardError = passphrase.fileHandleForReading
        } else {
            process.standardError = FileHandle.nullDevice
        }
        try process.run()
        try source.fileHandleForWriting.write(contentsOf: input)
        try source.fileHandleForWriting.close()
        let output = try sink.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let output, !output.isEmpty else { throw Failure.generation }
        return output
    }

    private static func makeArchive() throws -> Data {
        // Both OpenSSL invocations use anonymous pipes only. The login keychain
        // protects the complete record, including the PKCS#12 passphrase.
        let config = """
        [req]
        distinguished_name = subject
        x509_extensions = extensions
        [subject]
        [extensions]
        basicConstraints = critical,CA:FALSE
        keyUsage = critical,digitalSignature
        extendedKeyUsage = serverAuth,clientAuth

        """
        var pem = try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-sha256", "-days", "3650", "-subj", "/CN=Paneport", "-config", "/dev/stdin",
            "-keyout", "/dev/stdout"], input: Data(config.utf8))
        defer { pem.resetBytes(in: 0..<pem.count) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let archive = try openssl(["pkcs12", "-export", "-passout", "fd:2"],
                                  input: pem, password: secret.base64EncodedString())
        return secret + archive
    }

    private init(archive: Data) throws {
        guard archive.count > Self.secretLength else { throw Failure.invalidIdentity }
        let options: [String: Any] = [
            kSecImportToMemoryOnly as String: true,
            kSecImportExportPassphrase as String: archive.prefix(Self.secretLength).base64EncodedString()
        ]
        var items: CFArray?
        let status = SecPKCS12Import(archive.dropFirst(Self.secretLength) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        guard let records = items as? [[String: Any]], records.count == 1,
              let value = records[0][kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID() else { throw Failure.invalidIdentity }
        let ref = value as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(ref, &certificate) == errSecSuccess,
              let certificate, let identity = sec_identity_create(ref) else { throw Failure.invalidIdentity }
        self.identity = identity
        self.fingerprint = Self.digest(certificate)
    }

    private static func digest(_ certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02x", $0) }.joined()
    }

    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_local_identity(options, identity)
        sec_protocol_options_set_verify_block(options, { _, reference, complete in
            // Restrict this handshake to a single self-issued leaf. The local
            // anchor applies only to this connection, never to system trust.
            let trust = sec_trust_copy_ref(reference).takeRetainedValue()
            guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  chain.count == 1, let leaf = chain.first,
                  let subject = SecCertificateCopyNormalizedSubjectSequence(leaf),
                  let issuer = SecCertificateCopyNormalizedIssuerSequence(leaf),
                  CFEqual(subject, issuer),
                  SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                complete(false)
                return
            }
            complete(SecTrustEvaluateWithError(trust, nil))
        }, Self.verification)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 20
        return NWParameters(tls: tls, tcp: tcp)
    }

    /// Only a ready TLS session can yield a pairing code. Display the code
    /// locally on both machines and never send it over the pairing channel.
    static func peer(_ connection: NWConnection) -> (fingerprint: String, code: String)? {
        guard case .ready = connection.state,
              let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        let metadata = tls.securityProtocolMetadata
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13 else { return nil }
        var certificates: [SecCertificate] = []
        guard sec_protocol_metadata_access_peer_certificate_chain(metadata, { cert in
            certificates.append(sec_certificate_copy_ref(cert).takeRetainedValue())
        }), certificates.count == 1, let certificate = certificates.first else { return nil }
        let label = "EXPORTER-Paneport-pairing-v1"
        guard let secret = label.withCString({
            sec_protocol_metadata_create_secret(metadata, label.utf8.count, $0, 8)
        }) else { return nil }
        let bytes = secret as DispatchData
        guard bytes.count == 8 else { return nil }
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return (digest(certificate), String(format: "%06d", Int(value % 1_000_000)))
    }
}
