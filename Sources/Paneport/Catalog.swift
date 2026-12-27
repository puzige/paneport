import Foundation
import CoreGraphics

struct Item: Identifiable, Decodable, Hashable {
    let id: String
    let title: String
    let width: Int
    let height: Int
    let number: UInt32?
    let pid: Int32?
    // Older paired hosts and the SSH controller only offer Chrome windows.
    let bundleID: String?
    let appName: String?
    var viewOnly: Bool? = nil
    var instance: String? = nil
    var applicationID: String { bundleID ?? "com.google.Chrome" }
    var applicationName: String {
        if let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return String(name.prefix(96))
        }
        return isChrome ? "Google Chrome" : applicationID
    }
    var isChrome: Bool { applicationID == "com.google.Chrome" }

    struct Identity: Hashable {
        let application: String
        let id: String
        let pid: Int32?
        let number: UInt32?
        let viewOnly: Bool
        var instance: String? = nil
    }

    var identity: Identity {
        Identity(application: applicationID, id: id, pid: pid, number: number,
                 viewOnly: viewOnly == true, instance: instance)
    }

    init(id: String, title: String, width: Int, height: Int, number: UInt32? = nil, pid: Int32? = nil,
         bundleID: String? = nil, appName: String? = nil, viewOnly: Bool? = nil, instance: String? = nil) {
        self.id = id
        self.title = title
        self.width = width
        self.height = height
        self.number = number
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.viewOnly = viewOnly
        self.instance = instance
    }
}

struct ApplicationGroup: Identifiable {
    let id: String
    let name: String
    let windows: [Item]
    var ids: [String] { windows.map(\.id) }

    static func groups(_ items: [Item]) -> [ApplicationGroup] {
        Dictionary(grouping: items, by: \.applicationID).compactMap { key, windows in
            guard let first = windows.first else { return nil }
            return ApplicationGroup(id: key, name: first.applicationName, windows: windows)
        }.sorted { a,b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    // The high-performance login can change the catalog. Never expand the
    // user's selection silently or bind it to a replacement process.
    static func unchanged(_ previous: [Item], in current: [Item], wholeApps: Bool) -> Bool {
        let bundleIDs = Set(previous.map(\.applicationID))
        let ids = Set(previous.map(\.id))
        let candidates = current.filter { wholeApps ? bundleIDs.contains($0.applicationID) : ids.contains($0.id) }
        return !previous.isEmpty && previous.count == ids.count && candidates.count == previous.count &&
            Set(previous.map(\.identity)) == Set(candidates.map(\.identity)) &&
            previous.allSatisfy { old in
                old.viewOnly != true || candidates.contains {
                    $0.id == old.id && $0.width == old.width && $0.height == old.height
                }
            }
    }
}

struct RemoteBox: Decodable, Hashable {
    let x, y, width, height: Int
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    var valid: Bool {
        (540...2048).contains(width) && (340...960).contains(height) &&
            (min(0, 1920 - width)...max(0, 1920 - width)).contains(x) &&
            (0...(1080 - height)).contains(y)
    }
}

struct RemotePopup: Decodable, Hashable {
    let number: UInt32
    let box: RemoteBox
    let layer: Int
    var valid: Bool {
        number > 0 && (0...200).contains(layer) &&
        (1...1920).contains(box.width) && (1...1080).contains(box.height) &&
        (1-box.width..<1920).contains(box.x) && (1-box.height..<1080).contains(box.y)
    }
}

struct RemoteWindow: Decodable {
    let id: String
    let box: RemoteBox
    let clear, focus: Bool
    let active: Bool?
    let keyboard: Bool?
    let popups: [RemotePopup]?
    let blocked: [RemoteBox]?
    let number: UInt32
    let pid: Int32
    var viewOnly: Bool? = nil
    var bundleID: String? = nil
    var instance: String? = nil
    var nativeInput: Bool? = nil

    var validForDisplay: Bool {
        if nativeInput == true {
            // Coordinates belong to the host's actual display arrangement. They
            // must never become high-performance desktop input coordinates.
            return viewOnly != true && pid > 1 && number > 0 && id == "w\(pid)-\(number)" &&
                bundleID?.isEmpty == false && bundleID != "com.google.Chrome" && instance?.isEmpty == false &&
                (-65536...65536).contains(box.x) && (-65536...65536).contains(box.y) &&
                (80...4096).contains(box.width) && (80...4096).contains(box.height) &&
                box.width * box.height <= 5_000_000 && !clear && !focus &&
                active == false && keyboard == false && popups?.isEmpty == true && blocked?.isEmpty == true
        }
        guard viewOnly == true else { return box.valid }
        // At 2×, the capture and decoder allow at most 20 million pixels.
        return pid > 0 && number > 0 && id == "w\(pid)-\(number)" &&
            box.x == 0 && box.y == 0 && (80...4096).contains(box.width) &&
            (80...4096).contains(box.height) && box.width * box.height <= 5_000_000 &&
            !clear && !focus && active == false && keyboard == false &&
            popups?.isEmpty == true && blocked?.isEmpty == true
    }

    // Bind every reply to the user's catalog choice. Legacy control replies
    // have no process token and may omit the bundle, including over SSH.
    func matches(_ item: Item) -> Bool {
        guard validForDisplay, id == item.id, number > 0, pid > 0,
              item.number == nil || item.number == number,
              item.pid == nil || item.pid == pid,
              (item.viewOnly == true) == (viewOnly == true), instance == item.instance,
              bundleID == item.applicationID || (bundleID == nil && instance == nil) else { return false }
        guard viewOnly == true || nativeInput == true else { return true }
        return !item.isChrome && instance?.isEmpty == false && item.number == number && item.pid == pid &&
            item.width == box.width && item.height == box.height
    }
}

struct ChromeReply: Decodable {
    var done: Bool? = nil
    var directInput: Bool? = nil
    var nativeInput: Bool? = nil
    var hover: Bool? = nil
    var cursor: String? = nil
    let states: [RemoteWindow]?
    let items: [Item]?
    let error: String?
}

/// WindowServer and the remote pointer use the same top-left origin. Only
/// convert to AppKit's bottom-left coordinates when laying out a local panel.
struct PopupLayout {
    static let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let parent: CGRect
    let active: Bool
    let keyboard: Bool
    let popups: [RemotePopup]
    let blocked: [RemoteBox]

    init(_ state: RemoteWindow) {
        parent = state.box.rect
        guard let current = state.active else {
            // A pre-0.3.1 host doesn't provide a per-point obstruction map.
            active = state.viewOnly != true && state.box.valid && state.focus && state.clear
            keyboard = active
            popups = []
            blocked = []
            return
        }
        guard state.viewOnly != true, current, state.box.valid, let items = state.popups, items.count <= 4,
              Set(items.map(\.number)).count == items.count,
              items.allSatisfy({ $0.valid && $0.number != state.number }),
              let areas = state.blocked, areas.count <= 32,
              areas.allSatisfy({ (1...1920).contains($0.width) && (1...1080).contains($0.height)
                 && Self.screen.contains($0.rect) }) else {
            active = false
            keyboard = false
            popups = []
            blocked = []
            return
        }
        var surfaces = [state.box.rect]
        for item in items.reversed() {
            let r = item.box.rect
            // Native submenus can abut their parent menu without overlapping.
            let adjacent = surfaces.dropFirst().contains {
                let dx = max(r.minX - $0.maxX, $0.minX - r.maxX)
                let dy = max(r.minY - $0.maxY, $0.minY - r.maxY)
                return min(dx, dy) < 0 && max(dx, dy) <= 2
            }
            guard state.box.rect.intersects(r) || adjacent else {
                active = false
                keyboard = false
                popups = []
                blocked = []
                return
            }
            surfaces.append(r)
        }
        active = true
        keyboard = state.keyboard ?? areas.isEmpty
        popups = items
        blocked = areas
    }

    func frame(_ popup: RemotePopup, on local: CGRect) -> CGRect {
        let r = popup.box.rect
        return CGRect(x: local.minX + r.minX - parent.minX,
                      y: local.maxY - (r.maxY - parent.minY), width: r.width, height: r.height)
    }

    // A missing, stale or covered panel must never forward a click through
    // to the page. Safe motion over the rest of the window still goes through.
    func permits(_ point: CGPoint, source: RemotePopup?, visible: Bool) -> Bool {
        guard active, Self.screen.contains(point),
              !blocked.contains(where: { $0.rect.contains(point) }) else { return false }
        if let top = popups.first(where: { $0.box.rect.contains(point) }) {
            return visible && source == top
        }
        return source == nil && parent.contains(point)
    }
}
