import AppKit
import Network

/// Pass only the destination to Apple's client. Authentication, choice of
/// display type and the lifetime of the desktop session belong to macOS.
enum ScreenSharing {
    static let bundleID = "com.apple.ScreenSharing"

    static func destination(_ input: String) -> URL? {
        let host = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Endpoint(host: host, user: "mac").valid else { return nil }
        // Network accepts shortened or octal IPv4 notation. Require one unambiguous address.
        if let ip = IPv4Address(host) {
            guard ip.rawValue.map({ String($0) }).joined(separator: ".") == host else { return nil }
        } else if host.allSatisfy({ $0.isNumber || $0 == "." }) { return nil }
        var parts = URLComponents()
        parts.scheme = "vnc"
        parts.host = host
        return parts.url
    }

    @MainActor static func systemClient() -> URL? {
        // Ignore third-party VNC handlers, including copies outside macOS.
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
            .map { $0.resolvingSymlinksInPath() }
            .first {
                ($0.path.hasPrefix("/System/Applications/") ||
                 $0.path.hasPrefix("/System/Library/CoreServices/Applications/")) &&
                Bundle(url: $0)?.bundleIdentifier == bundleID
            }
    }

    @MainActor static func open(_ host: String) async throws {
        guard let url = destination(host), let app = systemClient() else { throw CocoaError(.fileNoSuchFile) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration)
    }
}
