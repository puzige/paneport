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
    private enum Failure: Error { case generation, invalidIdentity, memoryImport(OSStatus) }

    static func load() throws -> PeerIdentity {
        try load(from: LocalRecords())
    }

    /// An existing invalid or inaccessible identity must never be replaced.
    /// VMs without a Secure Enclave use a 0600 device key. Screen login
    /// passwords have no such fallback. Existing 0.3 pairings must re-pair.
    static func load(from records: LocalRecords) throws -> PeerIdentity {
        let name = "device-identity"
        func existing() throws -> PeerIdentity? {
            guard let bytes = try records.read(name) else { return nil }
            var pem = SecureEnclave.isAvailable ? try records.unseal(bytes, name: name) : bytes
            defer { pem.resetBytes(in: 0..<pem.count) }
            return try PeerIdentity(pem: pem)
        }
        if let saved = try existing() { return saved }
        var pem = try makePEM()
        defer { pem.resetBytes(in: 0..<pem.count) }
        let device = try PeerIdentity(pem: pem)
        let bytes = SecureEnclave.isAvailable ? try records.seal(pem, name: name) : pem
        if try records.write(bytes, name: name, replace: false) { return device }
        guard let winner = try existing() else { throw Failure.invalidIdentity }
        return winner
    }

    static func ephemeral() throws -> PeerIdentity {
        var pem = try makePEM()
        defer { pem.resetBytes(in: 0..<pem.count) }
        return try PeerIdentity(pem: pem)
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

    private static func makePEM() throws -> Data {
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
        return try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-sha256", "-days", "3650", "-subj", "/CN=Paneport", "-config", "/dev/stdin",
            "-keyout", "/dev/stdout"], input: Data(config.utf8))
    }

    private init(pem: Data) throws {
        // PKCS#12 is an in-memory bridge to sec_identity_t. Its temporary
        // passphrase is passed through a pipe and never persisted.
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let archive = try Self.openssl(["pkcs12", "-export", "-passout", "fd:2"],
                                       input: pem, password: secret)
        let options: [String: Any] = [
            kSecImportToMemoryOnly as String: true,
            kSecImportExportPassphrase as String: secret
        ]
        var items: CFArray?
        let status = SecPKCS12Import(archive as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw Failure.memoryImport(status) }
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
        sec_protocol_options_set_verify_block(options, { metadata, reference, complete in
            // Restrict this handshake to a single self-issued leaf. The local
            // anchor applies only to this connection, never to system trust.
            let trust = sec_trust_copy_ref(reference).takeRetainedValue()
            guard let leaf = Self.onlyCertificate(metadata),
                  SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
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

    /// Get the exact certificate supplied by TLS, before trust evaluation can
    /// attempt to complete a chain from any system or user trust store.
    private static func onlyCertificate(_ metadata: sec_protocol_metadata_t) -> SecCertificate? {
        var certificates: [SecCertificate] = []
        guard sec_protocol_metadata_access_peer_certificate_chain(metadata, { cert in
            certificates.append(sec_certificate_copy_ref(cert).takeRetainedValue())
        }), certificates.count == 1 else { return nil }
        return certificates.first
    }

    /// Only a ready TLS session can yield a pairing code. Display the code
    /// locally on both machines and never send it over the pairing channel.
    static func peer(_ connection: NWConnection) -> (fingerprint: String, code: String)? {
        guard case .ready = connection.state,
              let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        let metadata = tls.securityProtocolMetadata
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13 else { return nil }
        guard let certificate = onlyCertificate(metadata) else { return nil }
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
