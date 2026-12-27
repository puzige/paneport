import AppKit
import ApplicationServices
import ScreenCaptureKit
import os

/// A fresh, on-screen capture inventory. No AX permission or browser automation
/// is needed to enumerate it. The CG stack is still authoritative for z order.
enum WindowInventory {
    struct Record: Sendable {
        let pid: Int32
        let number: UInt32
        let bundle: String
        let frame: CGRect
        let title: String
    }

    // An opaque, process-local token is stable across list/control connections
    // on this host. A relaunch of either application invalidates the snapshot.
    static func instance(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_start_tvsec > 0 else { return nil }
        var hash = Hasher()
        hash.combine(pid)
        hash.combine(info.pbi_start_tvsec)
        hash.combine(info.pbi_start_tvusec)
        return String(UInt(bitPattern: hash.finalize()), radix: 16)
    }

    static func supportedSize(_ frame: CGRect) -> Bool {
        frame == frame.integral && (80...4096).contains(frame.width)
            && (80...4096).contains(frame.height) && frame.width * frame.height <= 5_000_000
    }

    // Called only on the serial controller worker. Never block AppKit's main loop.
    static func snapshot() throws -> [Record] {
        guard !Thread.isMainThread, CGPreflightScreenCaptureAccess() else {
            throw NativeWindows.Failure.changed
        }
        let result = OSAllocatedUnfairLock<[Record]?>(initialState: nil)
        let ready = DispatchSemaphore(value: 0)
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
            defer { ready.signal() }
            guard error == nil, let content else { return }
            let windows = content.windows.compactMap { window -> Record? in
                guard window.isOnScreen, window.windowLayer == 0, window.windowID > 0,
                      let owner = window.owningApplication, owner.processID > 0, owner.processID != getpid(),
                      owner.bundleIdentifier == "com.google.Chrome" || NativeWindows.supports(owner.bundleIdentifier),
                      supportedSize(window.frame) else { return nil }
                return Record(pid: owner.processID, number: window.windowID, bundle: owner.bundleIdentifier,
                              frame: window.frame, title: String((window.title ?? "").prefix(512)))
            }
            result.withLock { $0 = windows }
        }
        guard ready.wait(timeout: .now() + 4) == .success,
              let records = result.withLock({ $0 }) else { throw NativeWindows.Failure.changed }
        return records
    }

    static func ordered(_ records: [Record], stack: [NativeWindows.Surface]) -> [Record] {
        let byNumber = Dictionary(grouping: records, by: \.number)
        return stack.compactMap { row in
            guard row.layer == 0, row.pid > 0, row.pid != getpid(), row.number > 0,
                  let group = byNumber[row.number], group.count == 1, let hit = group.first,
                  hit.pid == row.pid, hit.frame == row.frame, supportedSize(row.frame) else { return nil }
            return hit
        }
    }

    // The optional bridge is a hint to bind an AX object, never a source of
    // capture permission. Some systems do not export it. With no ID, geometry
    // must be unique in both the AX list and the *entire* CG stack.
    private typealias GetID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let readID: GetID? = {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
        else { return nil }
        return unsafeBitCast(address, to: GetID.self)
    }()

    static func number(of element: AXUIElement) -> UInt32? {
        var number: CGWindowID = 0
        guard readID?(element, &number) == .success, number > 0 else { return nil }
        return number
    }

    struct Anchor {
        let number: UInt32?
        let frame: CGRect?
    }

    static func binding(_ target: Record, anchors: [Anchor], stack: [NativeWindows.Surface]) -> Int? {
        let exact = anchors.indices.filter { anchors[$0].number == target.number }
        if let index = exact.first {
            return exact.count == 1 && anchors[index].frame == target.frame ? index : nil
        }
        let matches = anchors.indices.filter { anchors[$0].frame == target.frame }
        guard matches.count == 1, let index = matches.first, anchors[index].number == nil,
              NativeWindows.unique(stack, pid: target.pid, frame: target.frame)?.number == target.number
        else { return nil }
        return index
    }

    // Known AX exclusions hold even when the geometry is changing. Never
    // infer a window identity or grant control from a title or stacking order.
    static func auxiliary(_ target: Record, peers: [Record], anchors: [Anchor],
                          excluded: (Int) -> Bool = { _ in false }) -> Bool {
        let exact = anchors.indices.filter { anchors[$0].number == target.number }
        if !exact.isEmpty { return exact.contains(where: excluded) }
        let unresolved = anchors.indices.filter { anchors[$0].number == nil && anchors[$0].frame == target.frame }
        if !unresolved.isEmpty { return unresolved.contains(where: excluded) }
        // Some apps publish a titleless backing plane exactly beneath a named
        // window. Without independent AX evidence, withhold that ambiguous
        // plane, but never suppress another named, independently captured window.
        return target.title.isEmpty && peers.contains {
            $0.pid == target.pid && $0.frame == target.frame && $0.number != target.number && !$0.title.isEmpty
        }
    }
}
