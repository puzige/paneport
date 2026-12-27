import Foundation

/// A saved destination is only a host name and a local account name.
struct Endpoint: Codable, Hashable, Identifiable {
    let host: String
    let user: String
    let peerID: String?
    let alias: String?
    var id: String { user + "@" + host }
    var displayName: String { alias ?? (host.hasSuffix(".local") ? String(host.dropLast(6)) : host) }

    init(host: String, user: String, peerID: String? = nil, alias: String? = nil) {
        self.peerID = peerID
        self.alias = alias
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var valid: Bool {
        let labels = host.components(separatedBy: ".")
        return !host.isEmpty && host.utf8.count <= 253 &&
            labels.allSatisfy { label in
                label.utf8.count <= 63 && label.range(of: #"\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z"#, options: .regularExpression) != nil
            } &&
            user.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z"#, options: .regularExpression) != nil
    }

    var sshArguments: [String] {
        precondition(valid && peerID == nil)
        return ["-T", "-oBatchMode=yes", "-oUseKeychain=no", "-oStrictHostKeyChecking=yes",
                "-oConnectTimeout=6", "-oConnectionAttempts=1", "-oServerAliveInterval=5",
                "-oServerAliveCountMax=2", "-oClearAllForwardings=yes", "-oForwardAgent=no",
                "-oForwardX11=no", "-oControlMaster=no", "-oControlPath=none",
                "-l", user, "--", host]
    }
}

enum PickMode: String, CaseIterable {
    case windows, application
}

struct Selection {
    static let limit = 2
    private(set) var ids: [String] = []
    mutating func clear() { ids = [] }

    @discardableResult
    mutating func toggle(_ id: String) -> Bool {
        if let i = ids.firstIndex(of: id) { ids.remove(at: i) }
        else if ids.count < Self.limit { ids.append(id) }
        else { return false }
        return true
    }

    @discardableResult
    mutating func selectAll(_ available: [String]) -> Bool {
        guard !available.isEmpty, available.count <= Self.limit, Set(available).count == available.count else { return false }
        ids = available
        return true
    }

    func fits(_ available: [String]) -> Bool {
        !ids.isEmpty && ids.count <= Self.limit &&
            ids.allSatisfy { wanted in available.filter { $0 == wanted }.count == 1 }
    }
}
