import AppKit

// Physical ANSI positions. Never use characters composed by the local input source.
enum RemoteKeys {
    static let symbols: [UInt16: UInt32] = {
        var keys: [UInt16: UInt32] = [
            36: 0xff0d, 48: 0xff09, 49: 32, 51: 0xff08, 53: 0xff1b, 76: 0xff8d,
            115: 0xff50, 116: 0xff55, 117: 0xffff, 119: 0xff57, 121: 0xff56,
            123: 0xff51, 124: 0xff53, 125: 0xff54, 126: 0xff52,
        ]
        func row(_ codes: [UInt16], _ labels: String) {
            precondition(codes.count == labels.utf8.count)
            for (code, byte) in zip(codes, labels.utf8) { keys[code] = UInt32(byte) }
        }
        row([50, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24], "`1234567890-=")
        row([12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 42], "qwertyuiop[]\\")
        row([0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39], "asdfghjkl;'")
        row([6, 7, 8, 9, 11, 45, 46, 43, 47, 44], "zxcvbnm,./")
        row([82, 83, 84, 85, 86, 87, 88, 89, 91, 92, 65, 67, 69, 75, 78, 81], "0123456789.*+/-=")
        return keys
    }()

    static func chord(_ event: NSEvent) -> (UInt32, [UInt32])? {
        let flags = event.modifierFlags
        guard let symbol = symbols[event.keyCode],
            !(flags.contains(.command) && event.keyCode == 12)
        else { return nil }
        var mods: [UInt32] = []
        if flags.contains(.control) { mods.append(0xffe3) }
        if flags.contains(.option) { mods.append(0xffe7) }
        if flags.contains(.shift) { mods.append(0xffe1) }
        if flags.contains(.command) { mods.append(0xffeb) }
        return (symbol, mods)
    }

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0)
            | (flags.contains(.option) ? 4 : 0) | (flags.contains(.command) ? 8 : 0)
    }
}
